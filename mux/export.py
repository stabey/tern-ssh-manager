"""Export reviewed source only, without repository history or local metadata."""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from manifest import SOURCE, approved_file


def check_locales(root):
    def fields(lang):
        data = json.loads((root / 'locales' / f'{lang}.json').read_text(encoding='utf-8'))
        return {key: sorted(re.findall(r'\{(\w+)\}', value)) for key, value in data.items()}

    en, zh = fields('en'), fields('zh')
    mismatches = [key for key in en.keys() | zh.keys() if en.get(key) != zh.get(key)]
    if mismatches:
        raise SystemExit('Translation keys or placeholders differ: ' + ', '.join(sorted(mismatches)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('destination', type=Path, help='New directory in an existing parent')
    dest = parser.parse_args().destination.absolute()
    if dest.exists() or dest.is_symlink():
        parser.error('Destination already exists; choose a new path')

    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        stage = Path(tmp) / 'source'
        for name in SOURCE:
            target = stage / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(approved_file(name), target)
        (stage / 'mux/build.sh').chmod(0o755)
        check_locales(stage)
        # Do not inherit a developer's ignore list or project-specific allow rules.
        env = {k: v for k, v in os.environ.items() if not k.startswith('GITLEAKS_')}
        subprocess.run(['gitleaks', 'dir', '--redact', '--no-banner', '--ignore-gitleaks-allow',
                        'source'], cwd=tmp, env=env, check=True)
        stage.rename(dest)
    print(f'Exported {len(SOURCE)} files to {dest}')


if __name__ == '__main__':
    main()
