import { join } from 'node:path';

// Whether this host is a rented machine of a cloud or VPS provider (WH-700, spec step 2a-1). There the private address of the host belongs to
// the provider's network, not to a warehouse: no phone reaches it, and the plain-http LAN listener would be open to that network. So setup
// and upgrade do not turn the LAN fallback on by default there (scripts/lan.mjs, defaultAction); `lan.sh on` by hand still does.
//
// Read from the machine only, nothing is sent anywhere (no metadata address is asked): the firmware (DMI/SMBIOS) strings the kernel shows
// to every user under /sys/class/dmi/id, and the Xen hypervisor's id under /sys/hypervisor. Only a string that names the provider itself
// counts: a provider sets it in the machines it rents out. The strings of a hypervisor alone never count (QEMU, KVM, VMware, VirtualBox,
// Xen, Hyper-V's "Microsoft Corporation" / "Virtual Machine", Proxmox, OpenStack), because a warehouse can run its server in such a VM on
// its own premises. Nothing readable, or nothing that matches: not a cloud host (the default-on applies). Each match names its signal.
const SIGNALS = [
  // [file under /sys/class/dmi/id, test, provider]
  ['sys_vendor', /^Amazon EC2$/i, 'Amazon EC2'],
  ['bios_vendor', /^Amazon EC2$/i, 'Amazon EC2'],
  ['bios_version', /\bamazon$/i, 'Amazon EC2'], // Xen-based EC2: "4.11.amazon"
  ['sys_vendor', /^Google$/i, 'Google Compute Engine'],
  ['product_name', /^Google Compute Engine$/i, 'Google Compute Engine'],
  // Azure's fixed asset tag; a Hyper-V VM on a local Windows machine has another (or none), so it is not taken for Azure.
  ['chassis_asset_tag', /^7783-7084-3265-9085-8269-3286-77$/, 'Microsoft Azure'],
  ['chassis_asset_tag', /^OracleCloud\.com$/i, 'Oracle Cloud'],
  ['chassis_asset_tag', /^HUAWEICLOUD$/i, 'Huawei Cloud'],
  ['sys_vendor', /^Alibaba Cloud$/i, 'Alibaba Cloud'],
  ['product_name', /^Alibaba Cloud ECS$/i, 'Alibaba Cloud'],
  ['sys_vendor', /^Tencent Cloud$/i, 'Tencent Cloud'],
  ['sys_vendor', /^DigitalOcean$/i, 'DigitalOcean'],
  ['sys_vendor', /^Hetzner$/i, 'Hetzner'],
  ['sys_vendor', /^(Linode|Akamai)$/i, 'Akamai (Linode)'],
  ['sys_vendor', /^Vultr$/i, 'Vultr'],
  ['sys_vendor', /^Scaleway$/i, 'Scaleway'],
  ['sys_vendor', /^UpCloud$/i, 'UpCloud'],
  ['product_name', /^Exoscale\b/i, 'Exoscale'],
];

// `readText(path)` returns the text of a file, or throws / returns null when it cannot be read. `sysDir` is /sys, or WAREHOUSE_SYS_DIR
// (tests). Returns { provider, signal } for the first match, or null.
export function cloudHostSignal(readText, sysDir = '/sys') {
  const read = path => { try { return String(readText(path) ?? '').trim(); } catch { return ''; } };
  for (const [file, test, provider] of SIGNALS) {
    const value = read(join(sysDir, 'class/dmi/id', file));
    if (value && test.test(value)) return { provider, signal: `${file} "${value.slice(0, 80)}"` };
  }
  // Xen-based EC2 without DMI strings: the hypervisor's id starts with "ec2".
  const uuid = read(join(sysDir, 'hypervisor/uuid'));
  if (/^ec2[0-9a-f-]{33}$/i.test(uuid)) return { provider: 'Amazon EC2', signal: 'hypervisor/uuid "ec2…"' };
  return null;
}

export const cloudHost = (env, readText) => cloudHostSignal(readText, env?.WAREHOUSE_SYS_DIR || '/sys');
