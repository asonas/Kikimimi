import contextlib
import io
import json
import shutil
from pathlib import Path
import tempfile
import unittest
from argparse import Namespace

import licenses


class LicenseTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.pkg = self.root / 'packages'
        self.checkout = self.pkg / 'checkouts/tiny'
        self.checkout.mkdir(parents=True)
        (self.checkout / 'LICENSE').write_bytes(b'Tiny original\n')
        self.folder = self.root / 'App/Licenses'
        self.folder.mkdir(parents=True)
        self.entry = dict(identity='tiny', name='Tiny', version='1.2.3', revision='abc', url='https://example.test',
                          texts=[dict(name='Tiny', license='MIT', source='LICENSE')], leftOut=[])
        self.manifest = dict(packages=[self.entry], notInApp=[])
        self.dependencies = [dict(packageRef=dict(identity='tiny'), subpath='tiny',
                                  state=dict(checkoutState=dict(version='1.2.3', revision='abc')))]
        (self.root / 'NOTICE').write_text('Tiny')
        (self.root / 'LICENSE').write_text('App terms')
        self.save()
        self.check('update')

    def save(self):
        (self.folder / 'licenses.json').write_text(json.dumps(self.manifest))
        (self.pkg / 'workspace-state.json').write_text(json.dumps(dict(object=dict(dependencies=self.dependencies))))

    def check(self, action='check', **kwargs):
        with contextlib.redirect_stdout(io.StringIO()):
            return '\n'.join(licenses.run(Namespace(root=self.root, packages=self.pkg, action=action,
                                                   products=kwargs.get('products'), app=kwargs.get('app'))))

    def assertRepair(self, message):
        self.assertIn('Tiny', message)
        self.assertIn('scripts/licenses.py update', message)
        self.assertIn("'" + str(self.pkg) + "'", message)

    def test_clean(self):
        self.assertEqual(self.check(), '')

    def test_missing_text(self):
        (self.folder / 'tiny/LICENSE').unlink()
        self.assertRepair(self.check())

    def test_version(self):
        self.dependencies[0]['state']['checkoutState']['version'] = '4.5.6'
        self.save()
        message = self.check()
        self.assertIn('Tiny is 4.5.6 (abc)', message)
        self.assertEqual(len(message.splitlines()), 1)
        self.assertIn('1.2.3', message)
        self.assertIn('4.5.6', message)
        self.assertIn('scripts/licenses.py update', message)

    def test_changed_text_same_version(self):
        (self.checkout / 'LICENSE').write_text('Changed terms\n')
        self.assertRepair(self.check())

    def test_new_package(self):
        self.dependencies.append(dict(packageRef=dict(identity='new'), subpath='new', state=dict(checkoutState=dict(version='3', revision='def'))))
        self.save()
        message = self.check()
        for part in ['new', '3', 'notInApp', 'NOTICE', 'scripts/licenses.py update']:
            self.assertIn(part, message)

    def test_removed_package(self):
        self.dependencies.clear()
        self.save()
        self.assertIn('Tiny is listed in App/Licenses/licenses.json, but this build no longer resolves it', self.check())

    def test_unresolved_texts_are_preserved(self):
        self.dependencies.clear()
        self.save()
        for action in ['check', 'update']:
            message = self.check(action)
            self.assertIn('Tiny is listed in App/Licenses/licenses.json, but this build no longer resolves it', message)
            self.assertNotIn('Unlisted stored', message)
            self.assertEqual((self.folder / 'tiny/LICENSE').read_bytes(), b'Tiny original\n')

    def test_new_license(self):
        (self.checkout / 'NOTICE-extra').write_text('New terms')
        self.assertRepair(self.check())
        self.assertIn('NOTICE-extra', self.check())

    def test_excerpt_gone(self):
        self.entry['texts'][0].update({'from': 'Absent', 'through': 'end'})
        self.save()
        self.assertRepair(self.check())
        self.assertIn('excerpt lines not found', self.check())

    def test_app_missing_text(self):
        app = self.root / 'Resources'
        app.mkdir()
        shutil.copytree(self.folder, app / 'Licenses')
        for name in ['LICENSE', 'NOTICE']:
            shutil.copyfile(self.root / name, app / name)
        self.assertEqual(self.check(app=app), '')
        (app / 'Licenses/tiny/LICENSE').unlink()
        self.assertIn('Licenses/tiny/LICENSE', self.check(app=app))

    def test_unlisted_stored_file(self):
        (self.folder / 'extra.txt').write_text('extra')
        self.assertIn('extra.txt', self.check())

    def test_notice_name_is_required(self):
        (self.root / 'NOTICE').write_text('Other software')
        self.assertIn('Tiny is absent from NOTICE', self.check())

    def test_left_out_file_disappears(self):
        self.entry['leftOut'] = [dict(source='COPYING', reason='Duplicate')]
        self.save()
        self.assertIn('leftOut COPYING no longer exists', self.check())

    def test_excluded_module_is_linked(self):
        self.manifest['packages'] = []
        self.manifest['notInApp'] = [dict(identity='tiny', module='TinyCLI', reason='CLI only')]
        self.save()
        products = self.root / 'Products'
        products.mkdir()
        (products / 'TinyCLI.o').write_bytes(b'object')
        self.assertIn('TinyCLI.o is linked', self.check(products=products))

    def test_excerpt_keeps_bytes(self):
        (self.checkout / 'LICENSE').write_bytes(b'Before\r\nStart terms\r\nend terms\r\nAfter\r\n')
        self.entry['texts'][0].update({'from': 'Start', 'through': 'end terms'})
        self.save()
        self.check('update')
        self.assertEqual((self.folder / 'tiny/LICENSE.txt').read_bytes(), b'Start terms\r\nend terms\r\n')
        self.assertEqual(self.check(), '')

    def test_update_repairs_version(self):
        self.dependencies[0]['state']['checkoutState']['version'] = '4.5.6'
        self.save()
        self.check('update')
        self.assertEqual(self.check(), '')
        self.assertEqual(json.loads((self.folder / 'licenses.json').read_text())['packages'][0]['version'], '4.5.6')


if __name__ == '__main__':
    unittest.main()
