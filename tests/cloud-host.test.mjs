// scripts/cloud-host.mjs (WH-700, spec step 2a-1): which machines show themselves as rented cloud or VPS hosts. No network; the /sys
// files are stubs.
import test from 'node:test';
import assert from 'node:assert/strict';
import { cloudHost, cloudHostSignal } from '../scripts/cloud-host.mjs';

const dmi = values => path => {
  const name = path.replace(/^\/sys\/(class\/dmi\/id\/)?/, '');
  if (name in values) return values[name];
  throw Object.assign(new Error(`ENOENT ${path}`), { code: 'ENOENT' });
};

test('each provider\'s own string marks the host, and the match names the file and the string', () => {
  for (const [file, value, provider] of [
    ['sys_vendor', 'Amazon EC2', 'Amazon EC2'],
    ['bios_vendor', 'Amazon EC2', 'Amazon EC2'],
    ['bios_version', '4.11.amazon', 'Amazon EC2'],
    ['sys_vendor', 'Google', 'Google Compute Engine'],
    ['product_name', 'Google Compute Engine', 'Google Compute Engine'],
    ['chassis_asset_tag', '7783-7084-3265-9085-8269-3286-77', 'Microsoft Azure'],
    ['chassis_asset_tag', 'OracleCloud.com', 'Oracle Cloud'],
    ['chassis_asset_tag', 'HUAWEICLOUD', 'Huawei Cloud'],
    ['sys_vendor', 'Alibaba Cloud', 'Alibaba Cloud'],
    ['product_name', 'Alibaba Cloud ECS', 'Alibaba Cloud'],
    ['sys_vendor', 'Tencent Cloud', 'Tencent Cloud'],
    ['sys_vendor', 'DigitalOcean', 'DigitalOcean'],
    ['sys_vendor', 'Hetzner', 'Hetzner'],
    ['sys_vendor', 'Linode', 'Akamai (Linode)'],
    ['sys_vendor', 'Akamai', 'Akamai (Linode)'],
    ['sys_vendor', 'Vultr', 'Vultr'],
    ['sys_vendor', 'Scaleway', 'Scaleway'],
    ['sys_vendor', 'UpCloud', 'UpCloud'],
    ['product_name', 'Exoscale Compute Platform', 'Exoscale'],
  ]) {
    assert.deepEqual(cloudHostSignal(dmi({ [file]: `${value}\n` })), { provider, signal: `${file} "${value}"` }, `${file} ${value}`);
  }
});

test('Xen-based EC2 without DMI strings is known by the hypervisor id', () => {
  assert.deepEqual(cloudHostSignal(dmi({ 'hypervisor/uuid': 'ec2e1916-9099-7caf-fd21-012345abcdef\n' })), { provider: 'Amazon EC2', signal: 'hypervisor/uuid "ec2…"' });
  assert.equal(cloudHostSignal(dmi({ 'hypervisor/uuid': '00000000-0000-0000-0000-000000000000\n' })), null);
  assert.equal(cloudHostSignal(dmi({ 'hypervisor/uuid': 'ec2\n' })), null);
});

test('a warehouse server, physical or a VM on the premises, is not taken for a rented one', () => {
  for (const values of [
    { sys_vendor: 'Dell Inc.', product_name: 'PowerEdge T40', bios_vendor: 'Dell Inc.', chassis_asset_tag: 'Not Specified' },
    { sys_vendor: 'QEMU', product_name: 'Standard PC (i440FX + PIIX, 1996)', bios_vendor: 'SeaBIOS' },
    { sys_vendor: 'VMware, Inc.', product_name: 'VMware Virtual Platform', chassis_asset_tag: 'No Asset Tag' },
    { sys_vendor: 'innotek GmbH', product_name: 'VirtualBox' },
    { sys_vendor: 'Microsoft Corporation', product_name: 'Virtual Machine', chassis_asset_tag: '1234-5678-9012-3456-7890-1234-56' },
    { sys_vendor: 'Xen', product_name: 'HVM domU', bios_version: '4.17' },
    { sys_vendor: 'OpenStack Foundation', product_name: 'OpenStack Nova' },
    // Names that only contain a provider's: the string must be the provider's own.
    { sys_vendor: 'Googol Computers', product_name: 'Amazon Basics Desktop', bios_version: 'amazonite 2' },
  ]) assert.equal(cloudHostSignal(dmi(values)), null, JSON.stringify(values));
});

test('what cannot be read counts as not rented, and does not hide a file that can', () => {
  assert.equal(cloudHostSignal(() => { throw new Error('EACCES'); }), null);
  assert.equal(cloudHostSignal(() => null), null);
  assert.equal(cloudHostSignal(dmi({})), null);
  assert.deepEqual(cloudHostSignal(dmi({ product_name: 'Google Compute Engine' })), { provider: 'Google Compute Engine', signal: 'product_name "Google Compute Engine"' });
});

test('WAREHOUSE_SYS_DIR names the sys directory; /sys otherwise', () => {
  const asked = [];
  const read = path => { asked.push(path); return ''; };
  cloudHost({ WAREHOUSE_SYS_DIR: '/fake' }, read);
  assert.ok(asked.length > 0 && asked.every(path => path.startsWith('/fake/')), asked.join(' '));
  asked.length = 0;
  cloudHost({}, read);
  assert.ok(asked.length > 0 && asked.every(path => path.startsWith('/sys/')), asked.join(' '));
});
