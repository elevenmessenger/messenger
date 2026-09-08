"""Exercise the remote setup program without SSH, Stripe or real credentials."""
import ast
import contextlib
import io
import json
import os
import pathlib
import subprocess
import tempfile
import unittest
import urllib.error
from unittest.mock import patch

SOURCE = pathlib.Path(__file__).resolve().parents[1] / 'deploy/payments-test-setup.py'
REMOTE = next(ast.literal_eval(n.value) for n in ast.parse(SOURCE.read_text()).body
              if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == 'remote' for t in n.targets))

class SetupTests(unittest.TestCase):
    def test_test_only_atomic_env_preserves_credentials_and_real_newlines(self):
        host = 'test-donations.fi.dev.11ch.at'
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            env = root / (host + '.env')
            env.write_text('LCHAT_ADMIN_TOKEN=original\nLCHAT_DB=/data/test.db\nLCHAT_DONATION_PAYMENT_ORIGIN=https://test-payments.fi.dev.11ch.at\n')
            (root/'cloud.env').write_text('LCHAT_STRIPE_SECRET_KEY=sk_test_fixture\n')
            original_path = pathlib.Path
            original_temp = tempfile.mkstemp
            calls=[]
            mismatch=False
            def path(value):
                value=str(value)
                return original_path(directory+value[5:]) if value.startswith('/data') else original_path(value)
            def response(request, **_kwargs):
                calls.append(request.full_url)
                if mismatch and request.headers.get('Authorization')=='Bearer pk_test_fixture':
                    raise urllib.error.HTTPError(request.full_url,403,'Forbidden',{},io.BytesIO(b'{"error":{"code":"account_invalid"}}'))
                if '/accounts?' in request.full_url: data={'data':[{'id':'acct_test','charges_enabled':True}]}
                elif '/payment_intents' in request.full_url: data={'id':'pi_probe','client_secret':'pi_probe_secret_fixture'}
                else: data={'id':'we_test','secret':'whsec_fixture'}
                return contextlib.closing(io.BytesIO(json.dumps(data).encode()))
            with patch('pathlib.Path',side_effect=path), patch('sys.argv',['remote',host,'pk_test_fixture']), \
                 patch('urllib.request.urlopen',side_effect=response), \
                 patch('subprocess.check_output',return_value=host+' instance ready abc - canary - /run/lchat/'+host+'.sock\n'), \
                 patch('subprocess.run') as restart, \
                 patch('tempfile.mkstemp',side_effect=lambda **kwargs: original_temp(prefix=kwargs['prefix'],dir=directory)), \
                 contextlib.redirect_stdout(io.StringIO()) as output:
                exec(compile(REMOTE,'remote','exec'),{})
                self.assertEqual(restart.call_args.args[0],['systemctl','restart','lchat@'+host])
                value=env.read_text()
                self.assertIn('LCHAT_ADMIN_TOKEN=original\n',value)
                self.assertIn('LCHAT_STRIPE_CONNECT_KEY=sk_test_fixture\n',value)
                self.assertNotIn('\\n',value)
                self.assertEqual(env.stat().st_mode & 0o777,0o600)
                self.assertNotIn('sk_test_fixture',output.getvalue())
                self.assertNotIn('whsec_fixture',output.getvalue())
                exec(compile(REMOTE,'remote','exec'),{})
                self.assertEqual(sum('/webhook_endpoints' in url for url in calls),1)
                before=env.read_text();mismatch=True
                with self.assertRaisesRegex(SystemExit,'403'):exec(compile(REMOTE,'remote','exec'),{})
                self.assertEqual(env.read_text(),before)
                self.assertTrue(calls[-1].endswith('/cancel'))
                (root/'cloud.env').write_text('LCHAT_STRIPE_SECRET_KEY=sk_live_fixture\n')
                before=env.read_text()
                with self.assertRaisesRegex(SystemExit,'non-test'):exec(compile(REMOTE,'remote','exec'),{})
                self.assertEqual(env.read_text(),before)

if __name__=='__main__':unittest.main()
