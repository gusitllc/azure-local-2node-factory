#!/usr/bin/env node
// build-deployment-settings.js  — generate the Microsoft.AzureStackHCI deploymentSettings PUT body,
// CONFIG-DRIVEN (reads env from config.env) and cloning the security/observability/QoS/intent shape
// from a known-good SIBLING cluster's deploymentSettings (so a new cluster matches a proven one).
//
//   source config.env
//   node lib/build-deployment-settings.js --template <sibling-deploymentSettings.json> [--mode Validate|Deploy] > deploy/<cluster>.json
//
// Required env: AZ_SUBSCRIPTION RESOURCE_GROUP CLUSTER_NAME NAMING_PREFIX AD_DOMAIN AD_OU KEYVAULT_NAME
//   WITNESS_STORAGE_ACCOUNT CUSTOM_LOCATION GATEWAY SUBNET_MASK DNS INFRA_IP_POOL_START INFRA_IP_POOL_END
//   NODE1_NAME NODE1_HOST_IP NODE2_NAME NODE2_HOST_IP STORAGE_VLANS
//   MGMT_ADAPTERS (e.g. "Port1,Port2")  STORAGE_ADAPTERS (e.g. "Port3,Port4")
// The sibling template supplies securitySettings, observability, intent overrides (RoCEv2/jumbo/QoS).
const fs = require('fs');
const E = (k, d) => { const v = process.env[k]; if (v === undefined || v === '') { if (d !== undefined) return d; console.error('missing env ' + k); process.exit(2); } return v; };
const args = process.argv.slice(2);
const templ = (args[args.indexOf('--template') + 1]) || process.env.SIBLING_TEMPLATE;
const mode = (args.includes('--mode') ? args[args.indexOf('--mode') + 1] : 'Validate');
if (!templ || !fs.existsSync(templ)) { console.error('need --template <sibling deploymentSettings json> (GET an existing cluster /deploymentSettings/default)'); process.exit(2); }
const sib = JSON.parse(fs.readFileSync(templ, 'utf8'));
const sd = (((sib.properties || {}).deploymentConfiguration || {}).scaleUnits || [])[0].deploymentData;

const SUB = E('AZ_SUBSCRIPTION'), RG = E('RESOURCE_GROUP'), KV = E('KEYVAULT_NAME');
const KVURL = 'https://' + KV + '.vault.azure.net';
const MACHINE = n => `/subscriptions/${SUB}/resourceGroups/${RG}/providers/Microsoft.HybridCompute/machines/${n}`;
const mgmt = E('MGMT_ADAPTERS', 'Port1,Port2').split(',').map(s => s.trim());
const stor = E('STORAGE_ADAPTERS', 'Port3,Port4').split(',').map(s => s.trim());
const vlans = E('STORAGE_VLANS', '711,712').split(',').map(s => s.trim());

// clone sibling intents, remap adapters to THIS hardware
const intents = JSON.parse(JSON.stringify(sd.hostNetwork.intents));
for (const it of intents) {
  if (it.trafficType.includes('Storage') && !it.trafficType.includes('Management')) {
    it.adapter = stor;
  } else {
    it.adapter = mgmt;
    // Management/Compute traffic is TCP — disable RDMA/RoCE on this intent (only Storage needs RDMA).
    // RDMA on a switched mgmt network without DCB/PFC fails AzStackHci_Network_Test_NetAdapter_RDMA_Operational.
    it.overrideAdapterProperty = true;
    it.adapterPropertyOverrides = { ...(it.adapterPropertyOverrides || {}), networkDirect: 'Disabled', networkDirectTechnology: '' };
  }
}
const nodes = [
  { name: E('NODE1_NAME'), ipv4Address: E('NODE1_HOST_IP') },
  { name: E('NODE2_NAME'), ipv4Address: E('NODE2_HOST_IP') },
];
const secNames = ['LocalAdminCredential', 'AzureStackLCMUserCredential', 'WitnessStorageKey'];

const deploymentData = {
  ...JSON.parse(JSON.stringify(sd)),
  namingPrefix: E('NAMING_PREFIX'),
  domainFqdn: E('AD_DOMAIN'),
  adouPath: E('AD_OU'),
  secretsLocation: KVURL + '/',
  secrets: secNames.map(n => ({ eceSecretName: n, secretName: n, secretLocation: KVURL + '/secrets/' + n })),
  cluster: { name: E('CLUSTER_NAME'), witnessType: 'Cloud', witnessPath: '', cloudAccountName: E('WITNESS_STORAGE_ACCOUNT'), azureServiceEndpoint: 'core.windows.net' },
  physicalNodes: nodes,
  infrastructureNetwork: [{
    useDhcp: false, subnetMask: E('SUBNET_MASK', '255.255.255.0'), gateway: E('GATEWAY'),
    dnsServers: E('DNS').split(',').map(s => s.trim()),
    ipPools: [{ startingAddress: E('INFRA_IP_POOL_START'), endingAddress: E('INFRA_IP_POOL_END') }],
  }],
  hostNetwork: {
    ...sd.hostNetwork, intents,
    storageConnectivitySwitchless: true, enableStorageAutoIp: true,
    storageNetworks: stor.map((a, i) => ({ name: 'StorageNetwork' + (i + 1), networkAdapterName: a, vlanId: vlans[i] || vlans[0] })),
  },
  optionalServices: { customLocation: E('CUSTOM_LOCATION') },
};
const body = {
  properties: {
    arcNodeResourceIds: nodes.map(n => MACHINE(n.name)),
    deploymentMode: mode,
    deploymentConfiguration: { version: (((sib.properties || {}).deploymentConfiguration || {}).version) || '10.0.0.0', scaleUnits: [{ deploymentData }] },
  },
};
process.stdout.write(JSON.stringify(body, null, 2));