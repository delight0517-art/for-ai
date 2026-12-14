// Run only for an explicit user-approved local installation. Never print the pairing secret.
const {spawnSync}=require('node:child_process');
const b=require('./bridge.cjs');
const code=b.newCode(['for_ai','detox','errand_radar']).code;
const message={jsonrpc:'2.0',id:1,method:'tools/call',params:{name:'connect',arguments:{code}}};
const r=spawnSync(process.execPath,[require.resolve('./bridge.cjs'),'mcp'],{input:JSON.stringify(message)+'\n',encoding:'utf8'});
const response=JSON.parse(r.stdout.trim());
if(response.result.isError)throw Error('Pairing failed');
console.log(JSON.stringify({mcpPairing:JSON.parse(response.result.content[0].text)}));
