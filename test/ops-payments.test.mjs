import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync,writeFileSync,readFileSync,rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join,resolve } from 'node:path';
import { spawnSync } from 'node:child_process';

test('payment provisioning rejects unsafe hosts, preserves routes and verifies isolation before publication', () => {
  const dir=mkdtempSync(join(tmpdir(),'payment-ops-'));
  const log=join(dir,'calls');
  writeFileSync(join(dir,'ssh'),`#!/usr/bin/env node
const fs=require('fs');const args=process.argv.slice(2).join(' ');
fs.appendFileSync(process.env.PAYMENT_TEST_LOG,args+'\\n');
if(args.includes('instances')) {
 console.log('HOST KIND STATUS VERSION HIBERNATE CANARY REPLICATION SOCKET');
 console.log('test-chat.example instance ready abc - canary - /run/lchat/test-chat.example.sock');
 if(process.env.PAYMENT_TEST_COLLISION) console.log('pay.example instance ready abc - - - /run/lchat/pay.example.sock');
} else if(args.includes('static/donation-payment.js')) console.log('stripe.confirmPayment');
else if(args.includes('donations/pay')) console.log('donation-payment.js');
else if(args.includes('write-out')) console.log(process.env.PAYMENT_TEST_BAD_ISOLATION?'200':'404');
`,{mode:0o755});
  const run=(args,extra={})=>spawnSync('sh',[resolve('deploy/ops-payments.sh'),...args],{encoding:'utf8',env:{...process.env,PATH:dir+':'+process.env.PATH,PAYMENT_TEST_LOG:log,...extra}});
  try {
    for(const host of ['same','a..example','a.-example','a;touch /tmp/nope','https://pay.example']) {
      assert.notEqual(run(['configure','test-chat.example',host]).status,0,host);
    }
    assert.notEqual(run(['configure','test-chat.example','test-chat.example']).status,0);
    writeFileSync(log,'');
    assert.notEqual(run(['configure','test-chat.example','pay.example'],{PAYMENT_TEST_COLLISION:'1'}).status,0);
    assert.ok(!readFileSync(log,'utf8').includes('env set'));
    writeFileSync(log,'');
    assert.notEqual(run(['configure','test-chat.example','pay.example'],{PAYMENT_TEST_BAD_ISOLATION:'1'}).status,0);
    assert.ok(!readFileSync(log,'utf8').includes('add-service'));
    writeFileSync(log,'');
    const result=run(['configure','test-chat.example','pay.example']);
    assert.equal(result.status,0,result.stderr);
    const calls=readFileSync(log,'utf8');
    assert.ok(calls.indexOf('env set')<calls.indexOf('add-service'));
    assert.ok(calls.indexOf('/sw.js')<calls.indexOf('add-service'));
    assert.ok(!calls.includes('STRIPE_CONNECT_KEY='));
  } finally { rmSync(dir,{recursive:true,force:true}); }
});
