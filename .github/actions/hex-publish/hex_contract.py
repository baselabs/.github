"""Shared Hex declaration, archive, changelog and tag checks."""
import gzip
import io
import json
import re
import subprocess
import tarfile

DECLARATION = '.github/hex-packages.json'
NAME = r'[a-z][a-z0-9_]*'
PACKAGE = rf'(?:baselabs/)?{NAME}'
NPM_NAME = r'(?:@[a-z0-9][a-z0-9_.-]*/)?[a-z0-9][a-z0-9_.-]*'
REPOSITORY_ASSET = r'[A-Za-z0-9_](?:[A-Za-z0-9_.-]{0,126}[A-Za-z0-9_-])?'
REPOSITORY_ARTIFACT = r'[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}'
VERSION = r'[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?'
VERSION_TAG = re.compile(rf'(?:baselabs_{NAME}-)?v({VERSION})')
CHANGELOG = re.compile(r'changelog(?:\.md|\.markdown|\.txt)?', re.IGNORECASE)
# Hex's archive limits. The actions also put a total limit on the members they retain.
MAX_COMPRESSED = 16 * 1024 * 1024
MAX_UNPACKED = 128 * 1024 * 1024
MAX_MARKER = 4 * 1024 * 1024


def require(condition, message):
    if not condition:
        raise ValueError(message)


def package_directory(value):
    if not isinstance(value, str) or (value != '.' and not all(
            re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_.-]*', part) for part in value.split('/'))):
        raise ValueError('package directory must be . or a repository-relative directory')
    return value


def package_path(directory, name):
    return name if directory == '.' else directory + '/' + name


def unique_object(pairs):
    record = dict(pairs)
    if len(record) != len(pairs):
        raise ValueError('JSON contains duplicate fields')
    return record


def repository_declaration(name, entry):
    require(len(name) <= 214 and re.fullmatch(NPM_NAME, name)
            and set(entry) == {'distribution', 'ecosystem', 'directory', 'artifact', 'files', 'checksum'},
            'repository package must use an npm name and declare distribution, ecosystem, directory, '
            'artifact, files and checksum')
    require(entry['ecosystem'] == 'npm', 'repository package ecosystem must be npm')
    require(len(package_directory(entry['directory'])) <= 255, 'repository package directory exceeds 255 characters')
    artifact = entry['artifact']
    require(isinstance(artifact, str) and artifact.count('{commit}') <= 1
            and re.fullmatch(REPOSITORY_ARTIFACT, artifact.replace('{commit}', '0' * 40)),
            'repository package artifact must expand to a 1-128 character name with at most one {commit}')
    files = entry['files']
    require(isinstance(files, list) and 2 <= len(files) <= 100
            and all(isinstance(name, str) and re.fullmatch(REPOSITORY_ASSET, name)
                    and not re.fullmatch(r'(?i:con|prn|aux|nul|com[1-9]|lpt[1-9])', name.split('.')[0])
                    for name in files)
            and len({name.lower() for name in files}) == len(files),
            'repository package files must contain 2-100 unique portable root filenames of 1-128 characters')
    require(entry['checksum'] in files, 'repository package checksum must name an entry in files')


def package_declarations(raw):
    try:
        data = json.loads(raw, object_pairs_hook=unique_object)
    except (ValueError, UnicodeError):
        raise ValueError('invalid Hex package declaration JSON') from None
    if not isinstance(data, dict):
        raise ValueError('Hex package declaration must be an object')
    hex_names = []
    for name, entry in data.items():
        if isinstance(entry, dict) and entry.get('distribution') == 'repository':
            repository_declaration(name, entry)
            continue
        if (not re.fullmatch(PACKAGE, name) or not isinstance(entry, dict)
                or set(entry) - {'directory', 'files', 'app', 'requirements', 'aliases'}
                or not {'directory', 'files', 'app', 'requirements'} <= entry.keys()):
            raise ValueError('each Hex package must declare directory, files, app and requirements')
        hex_names.append(name.rsplit('/', 1)[-1])
        package_directory(entry['directory'])
        require(isinstance(entry['app'], str) and re.fullmatch(NAME, entry['app']),
                'Hex declaration must name the OTP application')
        aliases = entry.get('aliases', [])
        require(isinstance(aliases, list) and all(isinstance(alias, str) and re.fullmatch(PACKAGE, alias)
                                                 for alias in aliases)
                and len(set(aliases)) == len(aliases), 'Hex aliases must be unique registry identities')
        requirements = entry['requirements']
        require(isinstance(requirements, dict), 'Hex requirements must be keyed by dependency package name')
        for dependency, spec in requirements.items():
            require(re.fullmatch(NAME, dependency) and isinstance(spec, dict)
                    and set(spec) == {'app', 'optional', 'requirement', 'repository'}
                    and isinstance(spec['app'], str) and re.fullmatch(NAME, spec['app'])
                    and type(spec['optional']) is bool
                    and isinstance(spec['requirement'], str) and spec['requirement']
                    and isinstance(spec['repository'], str) and re.fullmatch(NAME, spec['repository']),
                    'Hex requirements must declare app, optional, requirement and repository')
        files = entry['files']
        if (not isinstance(files, list) or 'mix.exs' not in files or not all(
                isinstance(path, str) and all(
                    re.fullmatch(r'[A-Za-z0-9_.-][A-Za-z0-9_.@+ -]*', segment)
                    and segment not in ('.', '..') for segment in path.split('/'))
                for path in files) or len(set(files)) != len(files)):
            raise ValueError('package files must be unique paths relative to the package directory')
    if len(set(hex_names)) != len(hex_names):
        raise ValueError('Hex package names must be unique within the repository')
    return data


def declarations(raw):
    return {name: spec for name, spec in package_declarations(raw).items() if 'distribution' not in spec}


def tag_name(package, version):
    return f'baselabs_{package.rsplit("/", 1)[-1]}-v{version}'


def artifact_name(package):
    require(isinstance(package, str) and re.fullmatch(PACKAGE, package), 'invalid Hex package name')
    return 'hex-' + (package.replace('/', '-') if '/' in package else 'hexpm-' + package)


def safe_archive_path(name):
    return (bool(name) and not set(name.split('/')) & {'', '.', '..'} and '\\' not in name
            and not any(ord(char) < 32 or ord(char) == 127 for char in name))


def tar_files(data, mode, *, markers=None, member_limit=MAX_UNPACKED, total_limit=MAX_UNPACKED):
    contents = {}
    consumed = 0
    if mode == 'r:gz':
        with gzip.GzipFile(fileobj=io.BytesIO(data)) as unpacked:
            data = unpacked.read(total_limit + 1)
        require(len(data) <= total_limit, 'archive exceeds its size limit')
    with tarfile.open(fileobj=io.BytesIO(data), mode='r:') as archive:
        for member in archive:
            name = member.name.removeprefix('./')
            if member.isdir() and name in ('', '.'):
                continue
            require(safe_archive_path(name), 'archive contains an unsafe path')
            if member.isdir() and (markers is None or name not in markers):
                continue
            require(member.isfile() and name not in contents, 'archive contains a duplicate, linked or non-file member')
            consumed += member.size
            require(0 <= member.size <= member_limit and consumed <= total_limit, 'archive exceeds its size limit')
            if markers is None or name in markers:
                require(markers is None or member.size <= MAX_MARKER, 'docs marker exceeds its size limit')
                contents[name] = archive.extractfile(member).read(member.size + 1)
                require(len(contents[name]) == member.size, 'archive member is truncated')
    return contents


def hex_contents(package):
    require(len(package) <= MAX_COMPRESSED, 'Hex archive exceeds its size limit')
    outer = tar_files(package, 'r:', total_limit=MAX_COMPRESSED)
    require('contents.tar.gz' in outer, 'Hex archive lacks unique contents.tar.gz')
    files = tar_files(outer['contents.tar.gz'], 'r:gz')
    require('mix.exs' in files, 'Hex package does not ship mix.exs')
    return files


def mix_version(raw):
    source = re.sub(r'(?m)^\s*#.*$', '', raw.decode('utf-8'))
    values = re.findall(r'\bversion:\s*"(' + VERSION + ')"', source)
    attribute = re.search(r'\bversion:\s*@([a-zA-Z_][a-zA-Z_0-9]*)\b', source)
    if attribute:
        values.extend(re.findall(r'(?m)^\s*@' + attribute[1] + r'\s+"(' + VERSION + ')"', source))
    return values[0] if len(set(values)) == 1 else None


def changelog_section(files, version, *, stamped=False):
    found = [raw for name, raw in files.items() if CHANGELOG.fullmatch(name)]
    require(len(found) == 1, 'package must ship one root CHANGELOG')
    lines = found[0].decode('utf-8').splitlines()
    headings = {}
    fence = None
    for index, line in enumerate(lines):
        if match := re.match(r' {0,3}(`{3,}|~{3,})(.*)$', line):
            mark, tail = match.groups()
            if fence is None:
                fence = mark
            elif mark.startswith(fence) and not tail.strip():
                fence = None
        elif fence is None and (match := re.match(
                r' {0,3}(#{1,6})(?:[ \t]+(.*?))?(?:[ \t]+#+)?[ \t]*$', line)):
            headings[index] = (len(match[1]), match[2] or '')
    token = re.compile(r'(?<![0-9A-Za-z.+-])v?' + re.escape(version) + r'(?![0-9A-Za-z.+-])')
    stamp = next((index for index, (_, title) in headings.items() if token.search(title)), None)
    require(stamp is not None, f'packaged CHANGELOG lacks version section: {version}')
    level = headings[stamp][0]

    def end(start):
        return next((i for i, (depth, _) in headings.items() if i > start and depth <= level), len(lines))

    def written(start):
        return any(line.strip() for i, line in enumerate(lines[start + 1:end(start)], start + 1)
                   if i not in headings)

    require(written(stamp), f'packaged CHANGELOG section for {version} is empty')
    if stamped:
        require(not any(i < stamp and depth == level and written(i) for i, (depth, _) in headings.items()),
                f'packaged CHANGELOG has entries above {version}')
    return '\n'.join(lines[stamp:end(stamp)]).strip() + '\n'


def git_file(repo, commit, path):
    """Read the exact regular file at a path, or None when absent or another object type."""
    prefix = ['git', '--no-replace-objects', '-C', str(repo)]
    row = subprocess.check_output([*prefix, 'ls-tree', '-z', commit, '--', f':(literal){path}'],
                                  stderr=subprocess.DEVNULL, timeout=30)
    if row.startswith((b'100644 blob ', b'100755 blob ')):
        return subprocess.check_output([*prefix, 'show', f'{commit}:{path}'],
                                       stderr=subprocess.DEVNULL, timeout=30)
    return None


def matches_legacy_tag(repo, tags, package, version, files, directory):
    legacy = 'v' + version
    if legacy not in tags:
        return False
    ref = f'refs/tags/{legacy}'
    raw = git_file(repo, ref, DECLARATION)
    if raw is not None:
        directory = declarations(raw).get(package, {}).get('directory', directory)
    path = package_path(directory, 'mix.exs')
    # A matching Mix file attributes the tag to this package, even when other tagged bytes
    # differ. Verification reports those differences instead of creating a second tag.
    return git_file(repo, ref, path) == files['mix.exs']
