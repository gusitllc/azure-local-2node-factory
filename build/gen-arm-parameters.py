#!/usr/bin/env python3
"""Generate the ARM quickstart (create-cluster) parameters JSON from config.env + rendered settings.

Reads:
  - env vars from a sourced config.env (CLUSTER_NAME, RESOURCE_GROUP, KEYVAULT_NAME, ...)
  - deploy/<CLUSTER_NAME>-deployment-settings.json (render first via lib/build-deployment-settings.js)
  - credentials: LA_B64 / LCM_B64 env vars (base64 of "user:password"), or files via LA_B64_FILE /
    LCM_B64_FILE — the same values that live in the Key Vault secrets LocalAdminCredential /
    AzureStackLCMUserCredential.

Writes: the path given as argv[1] (default: ./arm-parameters.local.json — gitignored pattern).
Usage:  source config.env && python build/gen-arm-parameters.py /e/tmp/params.json
"""
import json, os, sys, base64

def b64_input(var):
    v = os.environ.get(var, '')
    if not v and os.environ.get(var + '_FILE'):
        v = open(os.environ[var + '_FILE']).read().strip()
    if not v:
        sys.exit(f'ERROR: set {var} (base64 of user:password) or {var}_FILE')
    return base64.b64decode(v).decode().split(':', 1)

env = os.environ
need = ['CLUSTER_NAME','RESOURCE_GROUP','KEYVAULT_NAME','WITNESS_STORAGE_ACCOUNT','NAMING_PREFIX',
        'AD_OU','AD_DOMAIN','AZ_SUBSCRIPTION','NODE1_NAME','NODE2_NAME','NODE1_HOST_IP','NODE2_HOST_IP',
        'CUSTOM_LOCATION','HCI_RP_OBJECT_ID']
missing = [k for k in need if not env.get(k)]
if missing:
    sys.exit('ERROR: missing env: ' + ', '.join(missing) +
             '  (HCI_RP_OBJECT_ID = objectId of the "Microsoft.AzureStackHCI Resource Provider" SP in YOUR tenant)')

cluster = env['CLUSTER_NAME']
repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
settings_path = os.path.join(repo, 'deploy', f'{cluster}-deployment-settings.json')
d = json.load(open(settings_path, encoding='utf-8'))
sc = d['properties']['deploymentConfiguration']['scaleUnits'][0]['deploymentData']

la_user, la_pass = b64_input('LA_B64')
lcm_user, lcm_pass = b64_input('LCM_B64')
sub, rg = env['AZ_SUBSCRIPTION'], env['RESOURCE_GROUP']
mid = lambda n: f"/subscriptions/{sub}/resourceGroups/{rg}/providers/Microsoft.HybridCompute/machines/{n}"
sec = sc['securitySettings']; obs = sc['observability']; infra = sc['infrastructureNetwork'][0]; hn = sc['hostNetwork']
P = lambda v: {"value": v}
params = {
 "deploymentMode": P(env.get('DEPLOYMENT_MODE', 'Validate')),
 "keyVaultName": P(env['KEYVAULT_NAME']), "createNewKeyVault": P(env.get('CREATE_NEW_KV', 'false') == 'true'),
 "diagnosticStorageAccountName": P(env.get('DIAG_STORAGE_ACCOUNT', cluster + 'diagsa')),
 "clusterName": P(cluster),
 "witnessType": P("Cloud"), "clusterWitnessStorageAccountName": P(env['WITNESS_STORAGE_ACCOUNT']),
 "localAdminUserName": P(la_user), "localAdminPassword": P(la_pass),
 "AzureStackLCMAdminUsername": P(lcm_user), "AzureStackLCMAdminPassword": P(lcm_pass),
 "hciResourceProviderObjectID": P(env['HCI_RP_OBJECT_ID']),
 "arcNodeResourceIds": P([mid(env['NODE1_NAME']), mid(env['NODE2_NAME'])]),
 "domainFqdn": P(env['AD_DOMAIN']), "namingPrefix": P(env['NAMING_PREFIX']), "adouPath": P(env['AD_OU']),
 "securityLevel": P("Customized"),
 "driftControlEnforced": P(sec['driftControlEnforced']), "credentialGuardEnforced": P(sec['credentialGuardEnforced']),
 "smbSigningEnforced": P(sec['smbSigningEnforced']), "smbClusterEncryption": P(sec['smbClusterEncryption']),
 "bitlockerBootVolume": P(sec['bitlockerBootVolume']), "bitlockerDataVolumes": P(sec['bitlockerDataVolumes']),
 "wdacEnforced": P(sec['wdacEnforced']),
 "streamingDataClient": P(obs['streamingDataClient']), "euLocation": P(obs['euLocation']),
 "episodicDataUpload": P(obs['episodicDataUpload']),
 "configurationMode": P(sc['storage']['configurationMode']),
 "subnetMask": P(infra['subnetMask']), "defaultGateway": P(infra['gateway']),
 "startingIPAddress": P(infra['ipPools'][0]['startingAddress']), "endingIPAddress": P(infra['ipPools'][0]['endingAddress']),
 "dnsServers": P(infra['dnsServers']), "useDhcp": P(False),
 "physicalNodesSettings": P([{"name": env['NODE1_NAME'], "ipv4Address": env['NODE1_HOST_IP']},
                             {"name": env['NODE2_NAME'], "ipv4Address": env['NODE2_HOST_IP']}]),
 "networkingType": P("switchlessMultiServerDeployment"), "networkingPattern": P("hyperConverged"),
 "intentList": P(hn['intents']), "storageNetworkList": P(hn['storageNetworks']),
 "storageConnectivitySwitchless": P(hn['storageConnectivitySwitchless']), "enableStorageAutoIp": P(hn['enableStorageAutoIp']),
 "customLocation": P(env['CUSTOM_LOCATION']),
}
out = {"$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
       "contentVersion": "1.0.0.0", "parameters": params}
dest = sys.argv[1] if len(sys.argv) > 1 else 'arm-parameters.local.json'
open(dest, 'w', encoding='utf-8').write(json.dumps(out, indent=1))
print(f'wrote {dest} ({len(params)} parameters, mode={params["deploymentMode"]["value"]})')