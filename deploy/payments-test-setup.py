#!/usr/bin/env python3
"""Prepare only the named dev canary with existing Stripe test credentials.

Called by ops payments test-setup. Secrets stay on the dev box; only a saved
public key is sent there. Never accepts live keys or production hosts.
"""
import pathlib
import os
import re
import subprocess
import sys
import tomllib

host = sys.argv[1] if len(sys.argv) > 1 else ""
box = sys.argv[2] if len(sys.argv) > 2 else "elevendev-fi"
if not re.fullmatch(r"test-[a-z0-9-]+\.fi\.dev\.11ch\.at", host):
    raise SystemExit("Only a named Helsinki dev canary can receive test credentials.")
public = os.environ.get("LCHAT_STRIPE_CONNECT_PUBLISHABLE_KEY", "")
if not public:
    profile = tomllib.loads((pathlib.Path.home() / ".config/stripe/config.toml").read_text())["default"]
    public = profile.get("test_mode_pub_key", "")
if not re.fullmatch(r"pk_test_[A-Za-z0-9]+", public):
    raise SystemExit("Stripe CLI has no test publishable key. Log in locally first.")
remote = r'''
import json,os,pathlib,re,shlex,subprocess,sys,tempfile,urllib.request,urllib.parse,urllib.error
host,public=sys.argv[1:]
if not re.fullmatch(r'test-[a-z0-9-]+\.fi\.dev\.11ch\.at',host) or not public.startswith('pk_test_'): raise SystemExit('Invalid test target')
def read(path):
    result={}
    for line in path.read_text().splitlines():
        if '=' in line and not line.startswith('#'):
            k,v=line.split('=',1); parts=shlex.split(v);result[k]=parts[0] if parts else ''
    return result
path=pathlib.Path('/data')/(host+'.env')
current=read(path)
cloud=read(pathlib.Path('/data/cloud.env'))
key=cloud.get('LCHAT_STRIPE_SECRET_KEY','')
if not key.startswith(('sk_test_','rk_test_')): raise SystemExit('Refusing a non-test cloud key')
if not current.get('LCHAT_DONATION_PAYMENT_ORIGIN','').startswith('https://test-'): raise SystemExit('Configure the dev payment origin first')
# Confirm the target is a canary before any write, not just a hostname prefix.
rows=subprocess.check_output(['/opt/lchat/lchat','instances'],text=True).splitlines()
if not any(len(row.split())>=6 and row.split()[0]==host and row.split()[5]=='canary' for row in rows): raise SystemExit('Target is not flagged as a canary')
def api(path,form=None,authorization=None,account=None):
    data=urllib.parse.urlencode(form).encode() if form is not None else None
    headers={'Authorization':'Bearer '+(authorization or key)}
    if account:headers['Stripe-Account']=account
    request=urllib.request.Request('https://api.stripe.com'+path,data=data,headers=headers)
    try:
        with urllib.request.urlopen(request,timeout=30) as response:return json.load(response)
    except urllib.error.HTTPError as error:
        body=json.load(error)
        raise SystemExit('Stripe test setup failed: HTTP '+str(error.code)+' '+str(body.get('error',{}).get('code','request_failed')))
accounts=api('/v1/accounts?limit=100')['data']
account=next((a['id'] for a in accounts if a.get('charges_enabled')),None)
if not account:raise SystemExit('No charge-enabled Connect test account exists; complete test onboarding first')
# Validate the public/secret/account pairing BEFORE any configuration change.
# The probe is never confirmed or charged and is canceled even on mismatch.
probe=api('/v1/payment_intents',{'amount':'100','currency':'eur','payment_method_types[]':'card','metadata[donation_probe]':'1'},account=account)
try:
    api('/v1/payment_intents/'+probe['id']+'?'+urllib.parse.urlencode({'client_secret':probe['client_secret']}),authorization=public,account=account)
finally:
    api('/v1/payment_intents/'+probe['id']+'/cancel',{},account=account)
# Do not create another endpoint when repeating this operation.
webhook_id=current.get('LCHAT_DONATION_TEST_WEBHOOK_ID','')
secret=current.get('LCHAT_STRIPE_CONNECT_WEBHOOK_SECRET','')
if not webhook_id or not secret:
    endpoint=api('/v1/webhook_endpoints',{'url':'https://'+host+'/api/billing/webhook','connect':'true','enabled_events[]':'payment_intent.succeeded','description':'Disposable donation canary '+host})
    webhook_id,secret=endpoint['id'],endpoint['secret']
updates={'LCHAT_STRIPE_CONNECT_KEY':key,'LCHAT_STRIPE_CONNECT_WEBHOOK_SECRET':secret,'LCHAT_STRIPE_CONNECT_PUBLISHABLE_KEY':public,'LCHAT_DONATION_TEST_WEBHOOK_ID':webhook_id}
# Preserve all unrelated settings and the canary admin token. Secrets are
# written atomically with their existing ownership, never argv or stdout.
lines=[line for line in path.read_text().splitlines() if line.partition('=')[0] not in updates]
lines.extend(k+'='+shlex.quote(v) for k,v in updates.items())
stat=path.stat()
fd,temp=tempfile.mkstemp(prefix='.donation-test-',dir='/data')
try:
    os.fchmod(fd,0o600);os.fchown(fd,stat.st_uid,stat.st_gid)
    with os.fdopen(fd,'w') as output:output.write('\n'.join(lines)+'\n')
    os.replace(temp,path)
finally:
    if os.path.exists(temp):os.unlink(temp)
subprocess.run(['systemctl','restart','lchat@'+host],check=True)
print(json.dumps({'test_account':account,'test_webhook':webhook_id,'configured':True,'donations_enablement':'unchanged'}))
'''
result = subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", box,
                         "python3", "-", host, public], input=remote, text=True)
raise SystemExit(result.returncode)
