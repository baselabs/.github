"""Check release archives and carry qualified bytes into publication."""
import hashlib
import io
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tarfile
import zipfile

from hex_contract import (DECLARATION, MAX_COMPRESSED, MAX_MARKER, PACKAGE, VERSION,
                          artifact_name, changelog_section, declarations, git_file, hex_contents,
                          matches_legacy_tag, mix_version, package_directory, package_path,
                          require, tag_name, tar_files, unique_object)

SHA = r'[0-9a-f]{40}'
HASH = r'[0-9a-f]{64}'
QUALIFIED_FILES = {'package.tar', 'docs.tar.gz', 'qualified.json'}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def git(*args):
    return subprocess.check_output(['git', '--no-replace-objects', *args], stderr=subprocess.DEVNULL)


def gh(*args, stdout=subprocess.PIPE):
    return subprocess.run(['gh', 'api', *args], stdout=stdout, stderr=subprocess.DEVNULL, check=True,
                          timeout=300).stdout


def output(**fields):
    with open(os.environ['GITHUB_OUTPUT'], 'a', encoding='utf-8') as handle:
        for name, value in fields.items():
            print(f'{name}={value}', file=handle)


def file_differences(files, expected):
    return sorted(expected - files.keys()), sorted(files.keys() - expected)


def checkout_declaration(package, directory, commit):
    require(git('rev-parse', 'HEAD').decode().strip() == commit, 'checkout differs from release commit')
    spec = declarations(git('show', f'{commit}:{DECLARATION}')).get(package)
    require(spec and spec['directory'] == directory, 'publish inputs differ from the package declaration')
    return spec


def check_source(commit, directory, files, *, repo='.'):
    for path, data in files.items():
        source = package_path(directory, path)
        require(git_file(repo, commit, source) == data, f'packaged file differs from the committed file: {path}')


def check_metadata(package, spec, files, work):
    metadata = json.loads((work / 'metadata.json').read_bytes(), object_pairs_hook=unique_object)
    version = metadata['version']
    require(isinstance(version, str) and re.fullmatch(VERSION, version)
            and mix_version(files['mix.exs']) == version,
            'archive version differs from the committed mix.exs version')
    require(metadata['app'] == spec['app'] and metadata['name'] == package.rsplit('/', 1)[-1],
            'archive name or OTP app differs from the committed declaration')
    require(metadata['requirements'] == spec['requirements'],
            'archive requirements differ from the committed declaration')
    paths = metadata['files']
    require(isinstance(paths, list) and all(isinstance(path, str) for path in paths)
            and len(set(paths)) == len(paths), 'archive metadata has invalid or duplicate paths')
    directories = {str(parent) for name in files for parent in Path(name).parents if str(parent) != '.'}
    require(set(files) <= set(paths) <= set(files) | directories,
            'archive metadata files differ from the committed file set')
    return version


def qualify(package, directory, commit, work):
    spec = checkout_declaration(package, directory, commit)
    files = hex_contents((work / 'package.tar').read_bytes())
    missing, extra = file_differences(files, set(spec['files']))
    require(not missing and not extra, f'package file set differs; missing={missing}, unexpected={extra}')
    check_source(commit, directory, files)
    version = check_metadata(package, spec, files, work)
    source_ref = json.loads((work / 'source-ref.json').read_bytes())
    check_source_ref(package, version, source_ref, files, directory)
    for name, data in files.items():
        path = work / 'unpacked' / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)


def docs_record(archive, name, version):
    require(len(archive) <= MAX_COMPRESSED, 'docs archive exceeds its size limit')
    markers = tar_files(archive, 'r:gz', markers={'index.html', 'release.json'})
    require(set(markers) == {'index.html', 'release.json'}, 'docs lack root index.html or release.json')
    record = json.loads(markers['release.json'], object_pairs_hook=unique_object)
    require(isinstance(record, dict) and set(record) - {'source_ref'} == {'package', 'version', 'commit'}
            and record['package'] == name and record['version'] == version
            and isinstance(record['commit'], str) and re.fullmatch(SHA, record['commit']),
            'docs release.json differs from the package identity')
    return record


def docs_commit(archive, name, version):
    return docs_record(archive, name, version)['commit']


class QualificationRunError(ValueError):
    pass


def qualification_artifact(repository, run_id, commit, name, run, jobs, artifacts, *, confirmed_expiry_only=False):
    if not isinstance(run, dict):
        raise QualificationRunError(f'qualification run {run_id}: expected one run object')
    head = run.get('head_repository')
    actual_repository = head.get('full_name') if isinstance(head, dict) else None
    if not isinstance(actual_repository, str) or actual_repository.lower() != repository.lower():
        raise QualificationRunError(f'qualification repository: expected {repository}, found {actual_repository!r}')
    for field, label, expected in (
            ('head_sha', 'release commit', commit), ('path', 'workflow', '.github/workflows/ci.yml'),
            ('event', 'event', 'push'), ('head_branch', 'branch', f'kci/{commit}'),
            ('status', 'status', 'completed'), ('conclusion', 'conclusion', 'success')):
        if run.get(field) != expected:
            raise QualificationRunError(f'qualification {label}: expected {expected}, found {run.get(field)!r}')
    qualified = [job for page in jobs for job in page['jobs'] if job.get('name') == 'qualified']
    conclusions = [job.get('conclusion') for job in qualified]
    if conclusions != ['success']:
        raise QualificationRunError('qualification must have one successful qualified job: '
                                    f"expected ['success'], found {conclusions!r}")
    candidates = [a for page in artifacts for a in page['artifacts']]
    found = [a for a in candidates if a.get('name') == name]
    hint = '' if confirmed_expiry_only else '. If it expired, push the landed commit to kci/<full sha>.'
    require(len(found) == 1, f'qualification must contain exactly one artifact named {name!r}; '
            f'found {len(found)} matches among {[a.get("name") for a in candidates[:20]]!r}{hint}')
    artifact, = found
    expired = artifact.get('expired')
    if expired is not False:
        if not confirmed_expiry_only:
            raise ValueError(f'artifact {name!r} expired or has unknown expiry: expected false, found '
                             f'{expired!r}; push the landed commit to kci/<full sha>')
        if expired is True:
            raise ValueError(f'artifact {name!r} expired; push the landed commit to kci/<full sha>')
        raise ValueError(f'artifact {name!r} has unknown retention status: expected false, found {expired!r}')
    source = artifact.get('workflow_run') or {}
    require((source.get('id'), source.get('head_sha')) == (int(run_id), commit),
            f'artifact {name!r} has invalid provenance: expected run {run_id} at {commit}, '
            f'found run {source.get("id")!r} at {source.get("head_sha")!r}')
    require(re.fullmatch(r'sha256:' + HASH, artifact.get('digest') or '')
            and type(artifact.get('id')) is int and artifact['id'] > 0,
            f'artifact {name!r} has invalid provenance: expected a positive id and a SHA-256 digest')
    return artifact


def unpack_qualification(archive, expected_digest, directory):
    require('sha256:' + digest(archive) == expected_digest, 'qualified artifact ZIP differs from GitHub digest')
    with zipfile.ZipFile(io.BytesIO(archive)) as zipped:
        members = zipped.infolist()
        names = {item.filename for item in members}
        require('docs.tar.gz' in names, 'qualified artifact must include docs.tar.gz')
        require(names == QUALIFIED_FILES and len(members) == len(QUALIFIED_FILES),
                'qualified artifact has unexpected or duplicate entries')
        for item in members:
            kind = stat.S_IFMT(item.external_attr >> 16)
            limit = MAX_MARKER if item.filename == 'qualified.json' else MAX_COMPRESSED
            require(kind in (0, stat.S_IFREG) and not item.is_dir() and item.file_size <= limit,
                    'qualified artifact contains a linked or oversized entry')
        for item in members:
            with zipped.open(item) as member:
                data = member.read(item.file_size + 1)
            require(len(data) == item.file_size, 'qualified artifact entry is truncated')
            (directory / item.filename).write_bytes(data)


def read_qualification_artifact(repository, run_id, commit, name, *, run=None, confirmed_expiry_only=False):
    api = f'repos/{repository}/actions/runs/{run_id}'
    if run is None:
        run = json.loads(gh(api))
    jobs = json.loads(gh('--paginate', '--slurp', f'{api}/jobs?filter=latest&per_page=100'))
    artifacts = json.loads(gh('--paginate', '--slurp', f'{api}/artifacts?per_page=100'))
    return qualification_artifact(repository, run_id, commit, name, run, jobs, artifacts,
                                  confirmed_expiry_only=confirmed_expiry_only)


def download_qualification(repository, run_id, commit, name, *, run=None):
    artifact = read_qualification_artifact(repository, run_id, commit, name, run=run)
    zipped = gh(f'repos/{repository}/actions/artifacts/{artifact["id"]}/zip')
    return zipped, artifact['digest']


def qualification(repository, run_id, commit, name, directory):
    zipped, checksum = download_qualification(repository, run_id, commit, name)
    unpack_qualification(zipped, checksum, directory)


def qualification_order(pages, commit):
    # Earliest first: every repeat dispatch of one release reuses the run that first qualified it.
    runs = [run for page in pages for run in page['workflow_runs']
            if run.get('head_sha') == commit and run.get('head_branch') == f'kci/{commit}'
            and run.get('event') == 'push' and run.get('conclusion') == 'success']
    require(runs, 'no successful ci.yml qualification for the release commit')
    return [str(run['id']) for run in sorted(runs, key=lambda run: (run['run_started_at'], run['id']))]


def retained(artifacts, name):
    return any(a.get('name') == name and a.get('expired') is False
               for page in artifacts for a in page['artifacts'])


def qualified_run(repository, commit, name):
    endpoint = (f'repos/{repository}/actions/workflows/ci.yml/runs?head_sha={commit}'
                '&status=success&per_page=100')
    for run_id in qualification_order(json.loads(gh('--paginate', '--slurp', endpoint)), commit):
        artifacts = json.loads(gh('--paginate', '--slurp',
                                  f'repos/{repository}/actions/runs/{run_id}/artifacts?per_page=100'))
        if retained(artifacts, name):
            return run_id
    require(False, 'no successful qualification retains this package artifact; push the landed commit to kci/<full sha>')


def fetch(package, directory, commit, work, qualified_run, default_branch):
    repository = os.environ['GITHUB_REPOSITORY']
    require(os.environ['GITHUB_EVENT_NAME'] == 'workflow_dispatch'
            and os.environ['GITHUB_REF'] == f'refs/heads/{default_branch}'
            and os.environ['GITHUB_WORKFLOW_REF'] ==
            f'{repository}/.github/workflows/publish.yml@refs/heads/{default_branch}',
            'publication must be dispatched from the default branch publish.yml')
    checkout_declaration(package, directory, commit)
    require(git('rev-parse', '--is-shallow-repository').strip() == b'false',
            'publication requires full checkout history and tags')
    git('merge-base', '--is-ancestor', commit, f'refs/remotes/origin/{default_branch}')
    qualification(repository, qualified_run, commit, artifact_name(package), work)


def check_qualified(package, directory, commit, work, spec, *, repo='.'):
    artifact = (work / 'package.tar').read_bytes()
    files = hex_contents(artifact)
    missing, extra = file_differences(files, set(spec['files']))
    require(not missing and not extra, 'qualified artifact file set differs from its package declaration')
    check_source(commit, directory, files, repo=repo)
    version = check_metadata(package, spec, files, work)
    changelog_section(files, version, stamped=True)
    docs = (work / 'docs.tar.gz').read_bytes()
    expected = {**identity(package, directory, commit, version),
                'package_sha256': digest(artifact), 'docs_sha256': digest(docs)}
    manifest = json.loads((work / 'qualified.json').read_bytes(), object_pairs_hook=unique_object)
    require(manifest == expected, 'qualified artifact identity or file checksums differ')
    record = docs_record(docs, package.rsplit('/', 1)[-1], version)
    require(record['commit'] == commit, 'qualified docs name another commit')
    check_source_ref(package, version, record.get('source_ref'), files, directory, repo=repo)
    return expected, files


def plan(package, directory, commit, work):
    spec = checkout_declaration(package, directory, commit)
    manifest, files = check_qualified(package, directory, commit, work, spec)
    version = manifest['version']
    refuse_tags(package, version, files, directory)
    (work / 'aliases.json').write_text(json.dumps(spec.get('aliases', [])), encoding='utf-8')
    return version


def release_tags(repo, scoped, legacy):
    return set(git('-C', str(repo), 'tag', '--list', scoped, legacy).decode().splitlines())


def check_source_ref(package, version, source_ref, files, directory, *, repo='.'):
    require(git('-C', str(repo), 'rev-parse', '--is-shallow-repository').strip() == b'false',
            f'{package}: source_ref validation needs full checkout history and tags (fetch-depth: 0)')
    scoped = tag_name(package, version)
    legacy = 'v' + version
    tags = release_tags(repo, scoped, legacy)
    required = legacy if matches_legacy_tag(repo, tags, package, version, files, directory) else scoped
    path = package_path(directory, 'mix.exs')
    declared = 'omitted' if source_ref is None else repr(source_ref)
    require(source_ref == required, f'{package}: {path} docs source_ref is {declared}; '
            f'required {required!r}. Set source_ref: "{required}" in the docs options.')


def refuse_tags(package, version, files, directory, *, repo='.'):
    scoped = tag_name(package, version)
    legacy = 'v' + version
    tags = release_tags(repo, scoped, legacy)
    require(scoped not in tags, f'package tag already exists: {scoped}')
    require(not matches_legacy_tag(repo, tags, package, version, files, directory),
            f'legacy tag already exists: {legacy}')


def identity(package, directory, commit, version):
    return {'package': package, 'directory': directory, 'commit': commit, 'version': version}


def assemble_release_assets(package, directory, commit, work, version, assets, *, repo='.'):
    name = package.rsplit('/', 1)[-1]
    served = (work / 'served-docs.tar.gz').read_bytes()
    published = docs_commit(served, name, version)
    require(published == commit, 'served docs name another commit')
    package_bytes = (work / 'package.tar').read_bytes()
    check_source(published, directory, hex_contents(package_bytes), repo=repo)
    assets.mkdir(parents=True, exist_ok=True)
    sums = []
    for filename, data in ((f'{name}-{version}.tar', package_bytes),
                           (f'{name}-{version}-docs.tar.gz', served)):
        (assets / filename).write_bytes(data)
        sums.append(f'{digest(data)}  {filename}\n')
    (assets / 'SHA256SUMS').write_text(''.join(sums), encoding='ascii')
    return published


def main():
    if len(sys.argv) == 3 and sys.argv[1] == 'artifact-name':
        print(artifact_name(sys.argv[2]))
        return
    mode, package, directory, commit, work, *extra = sys.argv[1:]
    require(re.fullmatch(PACKAGE, package) and re.fullmatch(SHA, commit), 'invalid Hex package or commit')
    directory = package_directory(directory)
    work = Path(work)
    if mode == 'qualify':
        qualify(package, directory, commit, work)
    elif mode == 'fetch':
        run, default_branch = extra
        run = run or qualified_run(os.environ['GITHUB_REPOSITORY'], commit, artifact_name(package))
        require(re.fullmatch(r'[1-9][0-9]*', run), 'qualification-run must be a positive run ID')
        fetch(package, directory, commit, work, run, default_branch)
        print(run)
    elif mode == 'plan':
        output(version=plan(package, directory, commit, work))
    elif mode == 'read-back':
        version, assets = extra
        output(commit=assemble_release_assets(package, directory, commit, work, version, Path(assets)))
    else:
        raise ValueError('invalid archive operation')


if __name__ == '__main__':
    try:
        main()
    except (OSError, EOFError, ValueError, KeyError, AttributeError, subprocess.SubprocessError,
            tarfile.TarError, zipfile.BadZipFile) as error:
        message = str(error) if type(error) in (ValueError, QualificationRunError) else 'could not read source or release evidence'
        raise SystemExit(f'Hex publication refused: {message}') from None
