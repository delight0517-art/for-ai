const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {spawnSync}=require('node:child_process');
const temp=fs.mkdtempSync(path.join(os.tmpdir(),'for-ai-connector-test-'));
process.env.FOR_AI_CONNECTOR_DATA=temp;
process.env.FOR_AI_BLUECLOUD_TOKEN_MIRROR=path.join(temp,'bluecloud_token.json');
process.env.FOR_AI_AUTO_STATE_FILE=path.join(temp,'auto_for_ai_state.json');
process.env.FOR_AI_AUTO_CONFIG_FILE=path.join(temp,'auto_for_ai_config.json');
const mockCredentialFile=path.join(temp,'mockAdminCredential.js');
fs.writeFileSync(mockCredentialFile,'module.exports={loadProjectEnv(){},adminBearer(){return {value:"mock-bearer"};},hasAdminCredential(){return false;},applyAdminAuth(_u,h){return h;}};\n');
process.env.FOR_AI_ADMIN_CREDENTIAL_FILE=mockCredentialFile;
process.env.FOR_AI_CLOUD_USERNAME='testuser';
process.env.FOR_AI_CLOUD_USER_ID='cu_test_user_1';
fs.writeFileSync(process.env.FOR_AI_AUTO_STATE_FILE,JSON.stringify({version:1,paused:false,onlychatPaused:false,updatedAtMs:1}));
fs.writeFileSync(process.env.FOR_AI_AUTO_CONFIG_FILE,JSON.stringify({version:1,executionMode:'onlychat',updatedAtMs:1}));
const b=require('./bridge.cjs');
process.on('exit',()=>fs.rmSync(temp,{recursive:true,force:true}));
test('pairing expires, is single-use, limits scopes and is revocable',()=>{
  assert.throws(()=>b.newCode(['outside']));
  const p=b.newCode(['for_ai']);
  assert.throws(()=>b.connect('wrong'));
  assert.deepEqual(b.connect(p.code).scopes,['for_ai']);
  assert.throws(()=>b.connect(p.code));
  assert.equal(b.authorize().enabled,false);
  assert.equal(fs.statSync(b.CONFIG).mode & 0o777,0o600);
  b.write(b.CONFIG,{paired:false,scopes:[]});assert.throws(()=>b.authorize());
  b.newCode(['detox']);const c=b.read(b.CONFIG,{});c.pending.expires=0;b.write(b.CONFIG,c);assert.throws(()=>b.connect('anything'));
});
test('pairing retains the configured destination identity',()=>{
  const deviceId='4e6820c4-4a63-4af2-b78d-96805039f7a1';
  b.setDeviceId(deviceId);
  const code=b.newCode(['for_ai']);
  b.connect(code.code);
  assert.equal(b.state().deviceId,deviceId);
  assert.throws(()=>b.setDeviceId('invalid'));
  b.write(b.CONFIG,{paired:false,scopes:[]});
});
test('status exposes exact cooldown and safe failure counters without credentials',()=>{
  const previous=b.read(b.CONFIG,{});
  const token='status-secret-token';
  try {
    b.write(b.CONFIG,{
      paired:true,enabled:false,scopes:['for_ai'],token,
      retryAt:Date.parse('2026-12-06T21:58:35.000Z'),serverFailureCount:302,rateLimitFailureCount:4,
      cloudIdentity:{username:'testuser',cloudUserId:'private-id'}
    });
    const status=b.state();
    assert.equal(status.retryAtKST,'2026-12-07T06:58:35+09:00');
    assert.equal(status.serverFailureCount,302);
    assert.equal(status.rateLimitFailureCount,4);
    assert.equal(JSON.stringify(status).includes(token),false);
    assert.equal(JSON.stringify(status).includes('private-id'),false);
  } finally {
    b.write(b.CONFIG,previous);
  }
});
test('local feedback queue includes older untriaged receipts without payload fields',()=>{
  const oldest='11111111-2222-4333-8444-555555555555';
  const newer='22222222-3333-4444-8555-666666666666';
  b.write(b.JOURNAL,{
    [newer]:{id:newer,project:'detox',status:'review_ready',triaged:false,createdAt:'2026-12-02T00:00:00Z',message:'private body',result:'private result'},
    [oldest]:{id:oldest,project:'risesync',status:'blocked',receiptStatus:'blocked',accepted:true,triaged:false,retryable:false,createdAt:'2026-11-01T00:00:00Z',body:'private body'},
    '33333333-4444-4555-8666-777777777777':{id:'33333333-4444-4555-8666-777777777777',project:'risesync',triaged:true}
  });
  const all=b.feedbackQueue(undefined,100);
  assert.equal(all.total,2);
  assert.deepEqual(all.requests.map(row=>row.id),[oldest,newer]);
  assert.equal(all.requests[0].project,'risesync');
  assert.equal(JSON.stringify(all).includes('private body'),false);
  assert.equal(JSON.stringify(all).includes('private result'),false);
  assert.throws(()=>b.feedbackQueue('outside'),/허용되지 않은 프로젝트/);
  assert.throws(()=>b.feedbackQueue(undefined,101),/1~100/);
});
test('Only Chat receives a minimized private connection snapshot',()=>{
  const onlyChatData=path.join(temp,'only-chat-data');
  fs.mkdirSync(onlyChatData,{recursive:true,mode:0o700});
  const token='a'.repeat(64);
  assert.equal(b.syncOnlyChatConnection({
    paired:true,enabled:true,token,scopes:['for_ai','detox','unlisted'],
    cloudIdentity:{username:'testuser',cloudUserId:'verified',verifiedAt:'private'},
    uiToken:'never-copy-this',error:'private'
  },onlyChatData),true);
  const file=path.join(onlyChatData,'for-ai-connector.json');
  const snapshot=JSON.parse(fs.readFileSync(file,'utf8'));
  assert.deepEqual(snapshot,{version:1,paired:true,enabled:true,scopes:['for_ai','detox'],token,
    cloudIdentity:{username:'testuser',cloudUserId:'verified'}});
  assert.equal(fs.statSync(file).mode&0o777,0o600);
  b.syncOnlyChatConnection({paired:false,enabled:false,scopes:[]},onlyChatData);
  assert.deepEqual(JSON.parse(fs.readFileSync(file,'utf8')),{version:1,paired:false,enabled:false,scopes:[]});
});
test('account verification and project boundaries fail closed',()=>{
  assert.equal(b.trusted({appId:'for_ai',username:'testuser'}),false);
  assert.equal(b.trusted({appId:'for_ai',accountMeta:{username:'testuser',cloudUserId:'cu_test_user_1'},developerIntent:true}),true);
  assert.equal(b.projectFor({message:'[새 For AI 작업 요청]\nFix my app'}),'for_ai');
  assert.equal(b.projectFor({message:'[새 For AI 작업 요청]\nDetox crash'}),'detox');
  assert.equal(b.projectFor({message:'[project:for_ai] edit UI'}),'for_ai');
  assert.equal(b.projectFor({message:'[project:errand_radar] 챙겨줘 버스 알림'}),'errand_radar');
  assert.equal(b.projectFor({message:'[새 For AI 작업 요청]\n챙겨줘 장소 알림'}),'errand_radar');
});
test('targeted requests are received only by their paired device',()=>{
  const first='4e6820c4-4a63-4af2-b78d-96805039f7a1';
  const second='f559e85c-4a2c-4d3a-8a7d-3d4072200494';
  const item={message:`Fix the issue [device:${first}]`};
  assert.equal(b.targetsThisDevice(item,{deviceId:first}),true);
  assert.equal(b.targetsThisDevice(item,{deviceId:second}),false);
  assert.equal(b.targetsThisDevice(item,{}),false);
  assert.equal(b.targetsThisDevice({message:'legacy request'},{deviceId:second}),false);
});
test('For AI untargeted and matching-device requests route to this paired Mac; other-device requests are skipped',()=>{
  const id='4e6820c4-4a63-4af2-b78d-96805039f7a1';
  assert.equal(b.routeFor({appId:'for_ai',message:'legacy request'},{}),'device');
  assert.equal(b.routeFor({appId:'for_ai',message:`[device:${id}] request`},{deviceId:id}),'device');
  assert.equal(b.routeFor({appId:'for_ai',message:`[device:${id}] request`},{deviceId:'f559e85c-4a2c-4d3a-8a7d-3d4072200494'}),'other_device');
  assert.equal(b.routeFor({appId:'unknown_app',message:'request'},{}),'ignore');
  assert.equal(b.routeFor({appId:'pomodoro_desktop',message:'request'},{}),'device');
  const calls=[];
  assert.equal(b.launchMoasis('/Applications/M-Oasis.app',(...args)=>{calls.push(args);return {status:0};}),true);
  assert.deepEqual(calls[0].slice(0,2),['/usr/bin/open',['-gj','/Applications/M-Oasis.app']]);
  assert.throws(()=>b.launchMoasis('/Applications/M-Oasis.app',()=>({status:1})),/백그라운드로 시작하지 못했습니다/);
});
test('Only Chat receipt parsing accepts its real queue contract and rejects unaccepted responses',()=>{
  const receipt=b.parseOnlyChatReceipt(202,{ok:true,receiptId:'opaque',taskId:'forai_abc',project:'for_ai',status:'queued',duplicate:false});
  assert.deepEqual(receipt,{accepted:true,duplicate:false,taskId:'forai_abc',receiptStatus:'queued'});
  const duplicate=b.parseOnlyChatReceipt(200,{ok:true,receiptId:'opaque',taskId:'forai_abc',project:'detox',status:'running',duplicate:true});
  assert.equal(duplicate.duplicate,true);
  assert.throws(()=>b.parseOnlyChatReceipt(202,{ok:false,taskId:'forai_abc',project:'for_ai',status:'queued'}),/수신 거절/);
  assert.equal(b.mapReceiptStatus('queued'),'queued');
  assert.equal(b.mapReceiptStatus('blocked'),'blocked');
  assert.equal(b.isTerminalReceiptStatus('blocked'),true);
});
test('Only Chat post and status calls use the paired bearer and scoped receipt routes',async()=>{
  const originalFetch=global.fetch;
  const requests=[];
  global.fetch=async(url,options)=>{
    const u=String(url);
    if(u.endsWith('/api/v1/account-chain') || u.endsWith('/api/status')) {
      return {ok:false,status:404,json:async()=>({ok:false})};
    }
    requests.push({url:u,options});
    return {ok:true,status:202,json:async()=>({ok:true,taskId:'forai_abc',project:'detox',status:'queued'})};
  };
  try {
    const item={id:'4e6820c4-4a63-4af2-b78d-96805039f7a1',message:'Detox crash'};
    const receipt=await b.postOnlyChatFeedback(item,'detox',{token:'paired-token'});
    assert.equal(receipt.taskId,'forai_abc');
    assert.equal(requests[0].url,'http://127.0.0.1:8899/api/integrations/for-ai/feedback');
    assert.equal(requests[0].options.headers.Authorization,'Bearer paired-token');
    assert.deepEqual(JSON.parse(requests[0].options.body),{feedbackId:item.id,project:'detox',message:item.message});
    global.fetch=async(url,options)=>{
      requests.push({url:String(url),options});
      return {ok:true,status:200,json:async()=>({ok:true,taskId:'forai_abc',project:'for_ai',status:'completed',errorCode:'PROVIDER_FAILURE',outcomeCode:'result_available_in_only_chat_session',analysisOnly:false,implementationCompleted:true,updatedAt:'2026-12-01T14:20:00.000Z',private:'must not leak',sessionId:'private-session',failureReason:'private reason',failureDiagnostic:{automaticRetry:false,manualReviewRequired:true,attempts:[{category:'provider_failure',provider:'account-router',rank:1,private:'must not leak'}]}})};
    };
    const status=await b.getOnlyChatFeedbackStatus(item.id,{token:'paired-token'});
    assert.equal(status.feedbackId,item.id);
    assert.equal(status.receiptStatus,'completed');
    assert.equal(status.errorCode,'provider_failure');
    assert.equal(status.outcomeCode,'result_available_in_only_chat_session');
    assert.equal(status.analysisOnly,false);
    assert.equal(status.implementationCompleted,true);
    assert.equal(status.updatedAt,'2026-12-01T14:20:00.000Z');
    assert.deepEqual(status.failureDiagnostic,{automaticRetry:false,manualReviewRequired:true,attempts:[{category:'provider_failure',provider:'account-router',rank:1}]});
    assert.equal(JSON.stringify(status).includes('must not leak'),false);
    assert.equal(JSON.stringify(status).includes('private-session'),false);
    assert.equal(JSON.stringify(status).includes('private reason'),false);
    assert.match(b.formatReceiptSummary({project:'for_ai',taskId:'forai_abc',receiptStatus:'failed',failureDiagnostic:status.failureDiagnostic}),/자동 재시도 안 함/);
    assert.equal(requests[1].url,`http://127.0.0.1:8899/api/integrations/for-ai/feedback/${item.id}`);
    assert.equal(requests[1].options.headers.Authorization,'Bearer paired-token');
  } finally {global.fetch=originalFetch;}
});
test('failed status without an allowlisted diagnostic leaves an explicit local no-retry receipt',async()=>{
  const id='b3e3a8a4-0101-4f3d-93df-4ea5c580ca2c';
  const previousConfig=b.read(b.CONFIG,{}), previousJournal=b.read(b.JOURNAL,{}), originalFetch=global.fetch;
  let reads=0;
  b.write(b.CONFIG,{paired:true,enabled:true,token:'paired-token',scopes:['for_ai']});
  b.write(b.JOURNAL,{[id]:{id,accepted:true,project:'for_ai',status:'running',receiptStatus:'running',taskId:'forai_diagnostic'} });
  global.fetch=async()=>{reads++;return {ok:true,status:200,json:async()=>({ok:true,feedbackId:id,taskId:'forai_diagnostic',project:'for_ai',status:'failed',errorCode:'PROVIDER_FAILURE'})};};
  try {
    await b.pollReceipts();
    const row=b.read(b.JOURNAL,{})[id];
    assert.equal(reads,1,'poll reads status once and never resubmits feedback');
    assert.deepEqual(row.failureDiagnostic,{automaticRetry:false,manualReviewRequired:true,diagnosticUnavailable:true,attempts:[]});
    assert.match(row.result,/진단이 상태 API에서 누락됨/);
    assert.match(row.result,/자동 재시도 안 함/);
    assert.equal(row.remoteErrorCode,'provider_failure');
    assert.equal(b.safeFailureDiagnostic({automaticRetry:true,attempts:[],diagnosticUnavailable:true}).automaticRetry,false);
  } finally {global.fetch=originalFetch;b.write(b.CONFIG,previousConfig);b.write(b.JOURNAL,previousJournal);}
});
test('getOnlyChatFeedbackStatus supplies fallback errorCode and safe failureDiagnostic when omitted by Only Chat',async()=>{
  const id='98d3a93b-3216-4070-8a19-f170403f9209';
  const previousJournal=b.read(b.JOURNAL,{});
  const originalFetch=global.fetch;
  global.fetch=async()=>({ok:true,status:200,json:async()=>({ok:true,feedbackId:id,taskId:'forai_506ebe1ae5ddca25abe5b4ca6eed9566',project:'for_ai',status:'failed'})});
  try {
    b.write(b.JOURNAL,{[id]:{id,feedbackId:id,accepted:true,project:'for_ai',status:'failed',receiptStatus:'failed',taskId:'forai_506ebe1ae5ddca25abe5b4ca6eed9566'}});
    const status=await b.getOnlyChatFeedbackStatus(id,{token:'paired-token'});
    assert.equal(status.errorCode,'failed_requires_review');
    assert.deepEqual(status.failureDiagnostic,{automaticRetry:false,manualReviewRequired:true,diagnosticUnavailable:true,attempts:[]});
    const row=b.read(b.JOURNAL,{})[id];
    assert.equal(row.remoteErrorCode,'failed_requires_review');
    assert.deepEqual(row.failureDiagnostic,{automaticRetry:false,manualReviewRequired:true,diagnosticUnavailable:true,attempts:[]});
    const queue=b.feedbackQueue('for_ai',100);
    const queuedRow=queue.requests.find(r=>r.id===id);
    assert.equal(queuedRow.errorCode,'failed_requires_review');
    assert.deepEqual(queuedRow.failureDiagnostic,{automaticRetry:false,manualReviewRequired:true,diagnosticUnavailable:true,attempts:[]});
  } finally {global.fetch=originalFetch;b.write(b.JOURNAL,previousJournal);}
});
test('pollReceipts backfills safe failureDiagnostic on failed local receipt even when status fetch fails',async()=>{
  const id='98d3a93b-3216-4070-8a19-f170403f9209';
  const previousConfig=b.read(b.CONFIG,{}), previousJournal=b.read(b.JOURNAL,{}), originalFetch=global.fetch;
  let reads=0;
  b.write(b.CONFIG,{paired:true,enabled:true,token:'paired-token',scopes:['for_ai']});
  b.write(b.JOURNAL,{[id]:{id,feedbackId:id,accepted:true,project:'for_ai',status:'failed',receiptStatus:'failed',taskId:'forai_506ebe1ae5ddca25abe5b4ca6eed9566'}});
  global.fetch=async()=>{reads++;return {ok:false,status:503,json:async()=>({})};};
  try {
    const err=await b.pollReceipts();
    assert.equal(reads,1);
    assert.match(err,/Only Chat HTTP 503/);
    const row=b.read(b.JOURNAL,{})[id];
    assert.equal(row.remoteErrorCode,'failed_requires_review');
    assert.deepEqual(row.failureDiagnostic,{automaticRetry:false,manualReviewRequired:true,diagnosticUnavailable:true,attempts:[]});
    const receipt=b.parseOnlyChatReceipt(200,{ok:true,taskId:'forai_506ebe1ae5ddca25abe5b4ca6eed9566',project:'for_ai',status:'failed',duplicate:true});
    assert.equal(receipt.errorCode,'failed_requires_review');
    assert.deepEqual(receipt.failureDiagnostic,{automaticRetry:false,manualReviewRequired:true,diagnosticUnavailable:true,attempts:[]});
  } finally {global.fetch=originalFetch;b.write(b.CONFIG,previousConfig);b.write(b.JOURNAL,previousJournal);}
});
test('trusted Blue Cloud feedback is durably receipted by Only Chat before upstream triage',async()=>{
  const credential=mockCredentialFile;
  const cached=require.cache[require.resolve(credential)], originalFetch=global.fetch;
  const previousConfig=b.read(b.CONFIG,{paired:false,enabled:false,scopes:[]});
  const pluginPath=path.join(b.DATA,'plugin.json');
  const previousPlugin=b.read(pluginPath,null);
  const id='4e6820c4-4a63-4af2-b78d-96805039f7a1';
  let onlyChatPosts=0, upstreamTriages=0, onlyChatStatusReads=0;
  require.cache[require.resolve(credential)]={exports:{
    loadProjectEnv(){},hasAdminCredential(){return true;},
    applyAdminAuth(_url,headers){return headers;}
  }};
  b.write(b.CONFIG,{paired:true,enabled:true,scopes:['for_ai'],token:'paired-token',cloudIdentity:{username:'testuser',cloudUserId:'cu_test_user_1'}});
  b.write(path.join(b.DATA,'plugin.json'),{token:'paired-token'});
  global.fetch=async(url,options={})=>{
    const parsed=new URL(String(url));
    if(parsed.origin===b.ONLY_CHAT_API && parsed.pathname==='/api/integrations/for-ai/feedback' && options.method==='POST'){
      onlyChatPosts++;
      assert.equal(options.headers.Authorization,'Bearer paired-token');
      return {ok:true,status:202,json:async()=>({ok:true,receiptId:'opaque',taskId:'forai_task1',project:'for_ai',status:'queued',duplicate:false})};
    }
    if(parsed.origin===b.ONLY_CHAT_API && parsed.pathname===`/api/integrations/for-ai/feedback/${id}`){
      onlyChatStatusReads++;
      return {ok:true,status:200,json:async()=>({ok:true,receiptId:'opaque',taskId:'forai_task1',project:'for_ai',status:'running'})};
    }
    if(parsed.hostname==='brainwire-f2gf.onrender.com' && parsed.pathname==='/api/schedule-feedback/summary')
      return {ok:true,status:200,json:async()=>({items:[{id}]})};
    if(parsed.hostname==='brainwire-f2gf.onrender.com' && parsed.pathname===`/api/schedule-feedback/${id}` && options.method==='GET')
      return {ok:true,status:200,json:async()=>({item:{id,appId:'for_ai',accountMeta:{username:'testuser',cloudUserId:'cu_test_user_1'},developerIntent:true,deleteRequested:false,message:'[새 For AI 작업 요청] Fix my app'}})};
    if(parsed.hostname==='brainwire-f2gf.onrender.com' && parsed.pathname===`/api/schedule-feedback/${id}` && options.method==='PATCH'){
      upstreamTriages++;
      assert.equal(JSON.parse(options.body).status,'triaged');
      return {ok:true,status:200,json:async()=>({ok:true})};
    }
    throw new Error(`Unexpected mocked request ${options.method || 'GET'} ${parsed.pathname}`);
  };
  try {
    await b.scan();
    let row=b.read(b.JOURNAL,{})[id];
    assert.equal(onlyChatPosts,1);
    assert.equal(upstreamTriages,1);
    assert.equal(row.accepted,true);
    assert.equal(row.taskId,'forai_task1');
    assert.equal(row.project,'for_ai');
    assert.equal(row.triaged,true);
    assert.equal(row.status,'queued');
    assert.equal(JSON.stringify(b.state().requests).includes('Fix my app'),false);
    await b.scan();
    row=b.read(b.JOURNAL,{})[id];
    assert.equal(onlyChatPosts,1,'same feedback ID must never enqueue twice');
    assert.equal(onlyChatStatusReads,1);
    assert.equal(row.status,'running');
  } finally {
    global.fetch=originalFetch;
    if(cached)require.cache[require.resolve(credential)]=cached;else delete require.cache[require.resolve(credential)];
    b.write(b.CONFIG,previousConfig);
    if(previousPlugin)b.write(pluginPath,previousPlugin);else fs.rmSync(pluginPath,{force:true});
  }
});
test('MCP requires pairing for private status',()=>{
  const request={jsonrpc:'2.0',id:1,method:'tools/call',params:{name:'status',arguments:{}}};
  const r=spawnSync(process.execPath,[path.join(__dirname,'bridge.cjs'),'mcp'],{input:JSON.stringify(request)+'\n',encoding:'utf8',env:process.env});
  const response=JSON.parse(r.stdout.trim());assert.equal(response.result.isError,true);
});
test('feedback triage is project-scoped, terminal-only, redacted and idempotent',()=>{
  const id='1409dfc9-61ce-441a-acc4-f26a6e571f40';
  b.write(b.JOURNAL,{[id]:{id,project:'for_ai',status:'review_ready',receiptStatus:'completed',triaged:false,message:'private feedback body'}});
  const result=b.triageFeedback(id,'needs_information','원인 미상 token=sk-secret');
  assert.equal(result.updated,true);
  assert.equal(result.triaged,true);
  const saved=b.read(b.JOURNAL,{})[id];
  assert.equal(saved.triageDisposition,'needs_information');
  assert.equal(saved.triageNote,'원인 미상 token=[redacted-key]');
  assert.equal(saved.message,undefined);
  assert.equal(JSON.stringify(result).includes('private feedback body'),false);
  assert.equal(b.triageFeedback(id,'needs_information','원인 미상 token=sk-secret').updated,false);
  assert.throws(()=>b.triageFeedback(id,'unknown'),/invalid_triage_disposition/);
  assert.throws(()=>b.triageFeedback('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','needs_information'),/for_ai_feedback_not_found/);
  b.write(b.JOURNAL,{[id]:{id,project:'detox',status:'review_ready',receiptStatus:'completed'}});
  assert.throws(()=>b.triageFeedback(id,'needs_information'),/for_ai_feedback_not_found/);
  b.write(b.JOURNAL,{[id]:{id,project:'for_ai',status:'running',receiptStatus:'running'}});
  assert.throws(()=>b.triageFeedback(id,'needs_information'),/feedback_not_terminal/);
});
test('MCP tool catalog exposes local feedback queue and bounded triage schemas',()=>{
  const requests=[
    {jsonrpc:'2.0',id:1,method:'initialize',params:{protocolVersion:'2024-11-05',capabilities:{},clientInfo:{name:'test',version:'1'}}},
    {jsonrpc:'2.0',method:'notifications/initialized'},
    {jsonrpc:'2.0',id:2,method:'tools/list'}
  ];
  const response=spawnSync(process.execPath,[path.join(__dirname,'bridge.cjs'),'mcp'],{input:requests.map(request=>JSON.stringify(request)).join('\n')+'\n',encoding:'utf8',env:process.env});
  const listingLine=response.stdout.split(/\r?\n/).find(line=>line.trim() && JSON.parse(line).id===2);
  assert.ok(listingLine,response.stderr);
  const listing=JSON.parse(listingLine);
  const queue=listing.result.tools.find(item=>item.name==='feedback_queue');
  assert.ok(queue.inputSchema.properties.project.enum.includes('risesync'));
  assert.ok(queue.inputSchema.properties.project.enum.includes('selah'));
  assert.equal(queue.inputSchema.properties.project.enum.includes('outside'),false);
  assert.equal(queue.inputSchema.properties.maxResults.maximum,100);
  assert.match(queue.description,/never calls Blue Cloud/);
  const todosTool=listing.result.tools.find(item=>item.name==='todos_query');
  assert.ok(todosTool.inputSchema.properties.project.enum.includes('selah'));
  const tool=listing.result.tools.find(item=>item.name==='feedback_triage');
  assert.deepEqual(tool.inputSchema.properties.disposition.enum,['reviewed_no_change','needs_information','action_taken','deferred']);
  assert.equal(tool.inputSchema.properties.note.maxLength,1000);
});
test('restart never automatically redispatches a started request',()=>{
  b.write(b.JOURNAL,{one:{id:'one',status:'running'}});assert.equal(b.recover(),true);
  assert.equal(b.read(b.JOURNAL,{}).one.status,'interrupted');
});
test('429 honors retry-after, prevents calls, resumes once and pause cancels resume',async()=>{
  const credential=mockCredentialFile;
  const cached=require.cache[require.resolve(credential)];
  const originalFetch=global.fetch;
  let calls=0;
  require.cache[require.resolve(credential)]={exports:{loadProjectEnv(){},hasAdminCredential(){return true;},applyAdminAuth(_u,h){return h;}}};
  global.fetch=async()=>{calls++;return {ok:false,status:429,headers:{get(){return '3600';}}};};
  try {
    b.write(b.CONFIG,{paired:true,enabled:true,scopes:['for_ai'],token:'test'});
    await b.scan();const limited=b.read(b.CONFIG,{});
    assert.equal(calls,1);assert.equal(limited.enabled,false);
    assert.ok(limited.retryAt>=Date.now()+3590000);
    await b.scan();assert.equal(calls,1);
    b.write(path.join(b.DATA,'plugin.json'),{token:'test'});
    await assert.rejects(b.main(['enable']));assert.equal(calls,1);
    const ocTemp=fs.mkdtempSync(path.join(os.tmpdir(),'forai-oc-429-'));
    assert.equal(b.syncOnlyChatConnection(limited, ocTemp),true);
    assert.equal(b.read(path.join(ocTemp,'for-ai-connector.json'),{}).enabled,true);
    await b.main(['pause']);assert.equal(b.read(b.CONFIG,{}).retryAt,undefined);
    assert.equal(b.syncOnlyChatConnection(b.read(b.CONFIG,{}), ocTemp),true);
    assert.equal(b.read(path.join(ocTemp,'for-ai-connector.json'),{}).enabled,false);
    fs.rmSync(ocTemp,{recursive:true,force:true});
    await b.scan();assert.equal(calls,1);
    b.write(b.CONFIG,{...limited,retryAt:Date.now()-1});
    global.fetch=async()=>{calls++;return {ok:true,json:async()=>({items:[]})};};
    await b.scan();assert.equal(calls,1+1+b.OWNER_APP_IDS.length);assert.equal(b.read(b.CONFIG,{}).enabled,true);
    assert.equal(b.read(b.CONFIG,{}).retryAt,undefined);
  } finally {global.fetch=originalFetch;if(cached)require.cache[require.resolve(credential)]=cached;else delete require.cache[require.resolve(credential)];}
});
test('repeated 429 responses grow the cooldown and a successful request resets the streak',async()=>{
  const credential=mockCredentialFile;
  const cached=require.cache[require.resolve(credential)];
  const originalFetch=global.fetch;
  const previousConfig=b.read(b.CONFIG,{});
  let calls=0;
  require.cache[require.resolve(credential)]={exports:{loadProjectEnv(){},hasAdminCredential(){return true;},applyAdminAuth(_u,h){return h;}}};
  global.fetch=async()=>{calls++;return {ok:false,status:429,headers:{get(){return '900';}}};};
  try {
    b.write(b.CONFIG,{paired:true,enabled:true,token:'test',scopes:['for_ai']});
    for(const [failures,expectedMs] of [[0,15*60*1000],[1,30*60*1000],[2,60*60*1000],[3,120*60*1000],[4,240*60*1000],[8,240*60*1000]]) {
      b.write(b.CONFIG,{...b.read(b.CONFIG,{}),enabled:true,retryAt:Date.now()-1,rateLimitFailureCount:failures});
      const started=Date.now();
      let observed;
      try { await b.api('/api/auth/me'); } catch(error) { observed=error; }
      assert.ok(observed,'a mocked 429 must reject');
      assert.ok(observed.retryAfterMs>=expectedMs);
      assert.equal(b.read(b.CONFIG,{}).rateLimitFailureCount,failures+1);
      assert.ok(b.read(b.CONFIG,{}).retryAt>=started+expectedMs);
    }
    assert.equal(calls,6);
    global.fetch=async()=>({ok:true,json:async()=>({ok:true})});
    b.write(b.CONFIG,{...b.read(b.CONFIG,{}),enabled:true,retryAt:Date.now()-1});
    await b.api('/api/auth/me');
    assert.equal(b.read(b.CONFIG,{}).rateLimitFailureCount,undefined);
    assert.equal(b.read(b.CONFIG,{}).rateLimitKey,undefined);
  } finally {
    global.fetch=originalFetch;
    if(cached)require.cache[require.resolve(credential)]=cached;else delete require.cache[require.resolve(credential)];
    b.write(b.CONFIG,previousConfig);
  }
});
test('feedback-history 429 cooldown survives unrelated auth success and resets on route success',async()=>{
  const credential=mockCredentialFile;
  const cached=require.cache[require.resolve(credential)],originalFetch=global.fetch;
  const previousConfig=b.read(b.CONFIG,{paired:false,enabled:false,scopes:[]});
  const pluginPath=path.join(b.DATA,'plugin.json'),previousPlugin=b.read(pluginPath,null);
  const requestCounts={'/api/auth/me':0,'/api/feedback/mine':0};
  let throttled=true;
  require.cache[require.resolve(credential)]={exports:{
    loadProjectEnv(){},hasAdminCredential(){return true;},adminBearer(){return {value:'test-session'};},
    applyAdminAuth(_url,headers){headers.Authorization='Bearer test-session';return headers;}
  }};
  b.write(b.CONFIG,{paired:true,enabled:false,scopes:['for_ai'],token:'paired-token'});
  b.write(pluginPath,{token:'paired-token'});
  global.fetch=async url=>{
    const pathname=new URL(String(url)).pathname;
    if(pathname in requestCounts) requestCounts[pathname]++;
    if(pathname==='/api/auth/me') return {ok:true,status:200,json:async()=>({user:{username:'testuser',cloudUserId:'cu_test_user_1'}})};
    if(pathname==='/api/feedback/mine') return throttled
      ? {ok:false,status:429,headers:{get(name){return name==='retry-after'?'900':null;}}}
      : {ok:true,status:200,json:async()=>({ok:true,items:[]})};
    throw new Error('unexpected request '+pathname);
  };
  try {
    for(const [failures,expectedMs] of [[0,15*60*1000],[1,30*60*1000]]) {
      b.write(b.CONFIG,{...b.read(b.CONFIG,{}),retryAt:Date.now()-1,rateLimitFailureCount:failures,
        ...(failures?{rateLimitKey:'/api/feedback/mine'}:{})});
      const started=Date.now();
      await assert.rejects(b.listForAiFeedback(),/HTTP 429/);
      const saved=b.read(b.CONFIG,{});
      assert.equal(saved.rateLimitFailureCount,failures+1);
      assert.equal(saved.rateLimitKey,'/api/feedback/mine');
      assert.ok(saved.retryAt>=started+expectedMs);
    }
    throttled=false;
    b.write(b.CONFIG,{...b.read(b.CONFIG,{}),retryAt:Date.now()-1});
    const recovered=await b.listForAiFeedback();
    assert.equal(recovered.count,0);
    const saved=b.read(b.CONFIG,{});
    assert.equal(saved.rateLimitFailureCount,undefined);
    assert.equal(saved.rateLimitKey,undefined);
    assert.deepEqual(requestCounts,{'/api/auth/me':3,'/api/feedback/mine':3});
  } finally {
    global.fetch=originalFetch;
    if(cached)require.cache[require.resolve(credential)]=cached;else delete require.cache[require.resolve(credential)];
    b.write(b.CONFIG,previousConfig);
    if(previousPlugin)b.write(pluginPath,previousPlugin);else fs.rmSync(pluginPath,{force:true});
  }
});
test('5xx pauses Blue Cloud polling and scan resumes after the stored backoff',async()=>{
  const credential=mockCredentialFile;
  const cached=require.cache[require.resolve(credential)];
  const originalFetch=global.fetch;
  const previousConfig=b.read(b.CONFIG,{});
  let calls=0;
  require.cache[require.resolve(credential)]={exports:{loadProjectEnv(){},hasAdminCredential(){return true;},applyAdminAuth(_u,h){return h;}}};
  global.fetch=async()=>{
    calls++;
    if(calls===1)return {ok:false,status:503,headers:{get(name){return name==='retry-after'?'120':null;}}};
    return {ok:true,json:async()=>({items:[]})};
  };
  try {
    b.write(b.CONFIG,{paired:true,enabled:true,token:'test',scopes:['for_ai']});
    await b.scan();
    const waiting=b.read(b.CONFIG,{});
    assert.equal(calls,1);
    assert.equal(waiting.enabled,false);
    assert.equal(waiting.serverFailureCount,1);
    assert.ok(waiting.retryAt>=Date.now()+119000);
    assert.match(waiting.error,/HTTP 503/);

    await b.scan();
    assert.equal(calls,1,'polling remains stopped before Retry-After expires');

    b.write(b.CONFIG,{...waiting,retryAt:Date.now()-1});
    await b.scan();
    assert.equal(calls,2+b.OWNER_APP_IDS.length,'polling resumes after the stored delay');
    const resumed=b.read(b.CONFIG,{});
    assert.equal(resumed.enabled,true);
    assert.equal(resumed.retryAt,undefined);
    assert.equal(resumed.serverFailureCount,undefined);
    assert.equal(resumed.error,null);
  } finally {
    global.fetch=originalFetch;
    if(cached)require.cache[require.resolve(credential)]=cached;else delete require.cache[require.resolve(credential)];
    b.write(b.CONFIG,previousConfig);
  }
});
test('5xx exponential fallback delay grows and remains capped at four hours',async()=>{
  const credential=mockCredentialFile;
  const cached=require.cache[require.resolve(credential)];
  const originalFetch=global.fetch;
  const previousConfig=b.read(b.CONFIG,{});
  let calls=0;
  require.cache[require.resolve(credential)]={exports:{loadProjectEnv(){},hasAdminCredential(){return true;},applyAdminAuth(_u,h){return h;}}};
  global.fetch=async()=>{calls++;return {ok:false,status:503,headers:{get(){return null;}}};};
  try {
    for (const [failures,expectedMs] of [[0,60000],[1,120000],[2,240000],[3,480000],[4,16*60*1000],[8,4*60*60*1000],[12,4*60*60*1000]]) {
      b.write(b.CONFIG,{paired:true,enabled:true,token:'test',scopes:['for_ai'],serverFailureCount:failures});
      const requestStartedAt=Date.now();
      let observed;
      try { await b.api('/api/auth/me'); } catch (error) { observed=error; }
      assert.ok(observed,'a mocked 503 must reject');
      assert.equal(observed.retryAfterMs,expectedMs);
      const saved=b.read(b.CONFIG,{});
      assert.equal(saved.serverFailureCount,failures+1);
      assert.ok(saved.retryAt>=requestStartedAt+expectedMs);
      assert.equal(saved.enabled,false);
    }
    assert.equal(calls,7);
  } finally {
    global.fetch=originalFetch;
    if(cached)require.cache[require.resolve(credential)]=cached;else delete require.cache[require.resolve(credential)];
    b.write(b.CONFIG,previousConfig);
  }
});
test('Mac session reuse verifies the exact account before handing token to local app',async()=>{
  const credential=mockCredentialFile;
  const cached=require.cache[require.resolve(credential)], originalFetch=global.fetch;
  require.cache[require.resolve(credential)]={exports:{loadProjectEnv(){},hasAdminCredential(){return true;},adminBearer(){return {value:'test-session'};},applyAdminAuth(_u,h){return h;}}};
  try {
    const code=b.newCode(['for_ai']).code;b.connect(code);
    global.fetch=async()=>({ok:true,json:async()=>({user:{username:'another',cloudUserId:'other'}})});
    await assert.rejects(b.linkedCloudSession());
    global.fetch=async()=>({ok:true,json:async()=>({user:{username:'testuser',cloudUserId:'cu_test_user_1'}})});
    const session=await b.linkedCloudSession();assert.equal(session.token,'test-session');
    assert.equal(b.state().accountVerified,true);
    assert.equal(JSON.stringify(b.state()).includes('test-session'),false);
  } finally {global.fetch=originalFetch;if(cached)require.cache[require.resolve(credential)]=cached;else delete require.cache[require.resolve(credential)];}
});

test('feedback history lists metadata and reads one exact item for the verified account',async()=>{
  const credential=mockCredentialFile;
  const cached=require.cache[require.resolve(credential)], originalFetch=global.fetch;
  const previousConfig=b.read(b.CONFIG,{paired:false,enabled:false,scopes:[]});
  const previousPlugin=b.read(path.join(b.DATA,'plugin.json'),null);
  const id='4e6820c4-4a63-4af2-b78d-96805039f7a1';
  const other='9e6820c4-4a63-4af2-b78d-96805039f7a2';
  const requests=[];
  let feedbackRouteCalls=0;
  require.cache[require.resolve(credential)]={exports:{
    loadProjectEnv(){},hasAdminCredential(){return true;},adminBearer(){return {value:'test-session'};},
    applyAdminAuth(_url,headers){headers.Authorization='Bearer test-session';return headers;}
  }};
  b.write(b.CONFIG,{paired:true,enabled:false,scopes:['for_ai'],token:'paired-token'});
  b.write(path.join(b.DATA,'plugin.json'),{token:'paired-token'});
  global.fetch=async(url,options={})=>{
    const parsed=new URL(String(url));requests.push({path:parsed.pathname,headers:options.headers});
    if(parsed.pathname==='/api/auth/me') return {ok:true,status:200,json:async()=>({user:{username:'testuser',cloudUserId:'cu_test_user_1'}})};
    if(parsed.pathname==='/api/feedback/mine') {
      feedbackRouteCalls++;
      if(feedbackRouteCalls===2) return {ok:false,status:404,json:async()=>({})};
      return {ok:true,status:200,json:async()=>({ok:true,items:[
        {id,createdAt:'2026-12-01T00:00:00Z',appId:'for_ai',appName:'For AI',kind:'bug',status:'new',scheduled:false,message:'private feedback body',accountMeta:{token:'must not escape'}},
        {id:other,appId:'detox',message:'other feedback'}
      ]})};
    }
    if(parsed.pathname==='/api/schedule-feedback/mine') return {ok:true,status:200,json:async()=>({ok:true,items:[
      {id,createdAt:'2026-12-01T00:00:00Z',appId:'for_ai',appName:'For AI',kind:'bug',status:'new',scheduled:false,message:'private feedback body',accountMeta:{token:'must not escape'}},
      {id:other,appId:'detox',message:'other feedback'}
    ]})};
    throw new Error('unexpected request '+parsed.pathname);
  };
  try {
    const listed=await b.listForAiFeedback(10);
    assert.equal(listed.items.length,2);
    assert.equal('message' in listed.items[0],false);
    assert.equal('accountMeta' in listed.items[0],false);
    assert.equal(requests.at(-1).headers['X-Cloud-App'],'for-ai');
    const read=await b.readForAiFeedback(id);
    assert.equal(read.found,true);
    assert.equal(read.item.message,'private feedback body');
    assert.equal(read.item.id,id);
    assert.equal(requests.filter(request=>request.path==='/api/auth/me').length,2);
    assert.equal(requests.filter(request=>request.path==='/api/schedule-feedback/mine').length,1);
    assert.equal(requests.at(-1).headers['X-Cloud-App'],'for-ai');
    await assert.rejects(b.readForAiFeedback('../invalid'));
  } finally {
    global.fetch=originalFetch;
    if(cached)require.cache[require.resolve(credential)]=cached;else delete require.cache[require.resolve(credential)];
    b.write(b.CONFIG,previousConfig);
    if(previousPlugin)b.write(path.join(b.DATA,'plugin.json'),previousPlugin);else fs.rmSync(path.join(b.DATA,'plugin.json'),{force:true});
  }
});

test('note attachment read is account-scoped, image-only, size-bounded, and hashes exact bytes',async()=>{
  const credential=mockCredentialFile;
  const cached=require.cache[require.resolve(credential)],originalFetch=global.fetch;
  const previousConfig=b.read(b.CONFIG,{paired:false,enabled:false,scopes:[]});
  const pluginPath=path.join(b.DATA,'plugin.json'),previousPlugin=b.read(pluginPath,null);
  const bytes=Buffer.from([137,80,78,71,13,10,26,10]);
  const requests=[];
  require.cache[require.resolve(credential)]={exports:{
    loadProjectEnv(){},hasAdminCredential(){return true;},
    adminBearer(){return {value:'test-session'};},
    applyAdminAuth(_url,headers){headers.Authorization='Bearer test-session';return headers;}
  }};
  b.write(b.CONFIG,{paired:true,enabled:false,scopes:['for_ai'],token:'paired-token'});
  b.write(pluginPath,{token:'paired-token'});
  global.fetch=async(url,options={})=>{
    const parsed=new URL(String(url));requests.push({parsed,options});
    if(parsed.pathname==='/api/auth/me') return {ok:true,status:200,json:async()=>({user:{username:'testuser',cloudUserId:'cu_test_user_1'}})};
    if(parsed.pathname==='/api/user/notes-sync') return {ok:true,status:200,json:async()=>({ok:true,cloudUserId:'cu_test_user_1',notes:[{id:'note_123',attachments:[{id:'att_123',name:'folder/screen.png',mimeType:'image/png',blobId:'blob_abc123'},{id:'att_big',name:'large.png',mimeType:'image/png',blobId:'blob_big123'}]}]})};
    if(parsed.pathname==='/api/for-ai/blobs/blob_abc123') return {ok:true,status:200,headers:{get(name){return name==='content-length'?'8':name==='content-type'?'image/png':null;}},arrayBuffer:async()=>bytes.buffer.slice(bytes.byteOffset,bytes.byteOffset+bytes.byteLength)};
    if(parsed.pathname==='/api/for-ai/blobs/blob_big123') return {ok:true,status:200,headers:{get(name){return name==='content-length'?'2097153':name==='content-type'?'image/png':null;}},arrayBuffer:async()=>{throw new Error('must reject announced oversize before reading');}};
    throw new Error('unexpected request '+parsed.pathname);
  };
  try {
    const item=await b.readForAiNoteAttachment('note_123','att_123');
    assert.equal(item.username,'testuser');
    assert.equal(item.name,'screen.png');
    assert.equal(item.mimeType,'image/png');
    assert.equal(item.sizeBytes,bytes.length);
    assert.equal(item.sha256,require('node:crypto').createHash('sha256').update(bytes).digest('hex'));
    assert.deepEqual(Buffer.from(item.dataBase64,'base64'),bytes);
    assert.equal(requests.at(-1).options.headers.Authorization,'Bearer test-session');
    assert.equal(requests.at(-1).options.headers['X-Cloud-App'],'for-ai');
    await assert.rejects(b.readForAiNoteAttachment('note_123','other_attachment'),/not found/);
    await assert.rejects(b.readForAiNoteAttachment('note_123','att_big'),/2 MiB/);
    await assert.rejects(b.readForAiNoteAttachment('../invalid','att_123'),/note\/attachment ID/);
    assert.equal(requests.filter(request=>request.parsed.pathname==='/api/for-ai/blobs/blob_abc123').length,1);
  } finally {
    global.fetch=originalFetch;
    if(cached)require.cache[require.resolve(credential)]=cached;else delete require.cache[require.resolve(credential)];
    b.write(b.CONFIG,previousConfig);
    if(previousPlugin)b.write(pluginPath,previousPlugin);else fs.rmSync(pluginPath,{force:true});
  }
});

test('owner app feedback (Pomodoro/Detox) is trusted only for the paired account and maps to projects',()=>{
  const base={accountMeta:{username:'testuser',cloudUserId:'cu_test_user_1'},message:'x'};
  assert.equal(b.trusted({...base,appId:'pomodoro_desktop'}),true);
  assert.equal(b.trusted({...base,appId:'moa'}),true);
  assert.equal(b.trusted({...base,appId:'pomodoro_desktop',accountMeta:{username:'other',cloudUserId:'cu_x'}}),false);
  assert.equal(b.trusted({appId:'pomodoro_desktop',message:'x'}),false);
  assert.equal(b.trusted({...base,appId:'pomodoro_desktop',deleteRequested:true}),false);
  assert.equal(b.trusted({...base,appId:'for_ai'}),false);
  assert.equal(b.projectFor({appId:'pomodoro_desktop',message:'hello'}),'pomodoro');
  assert.equal(b.projectFor({appId:'moa',message:'hello'}),'detox');
});
test('feedback mode accepts only auto or inbox',()=>{
  assert.throws(()=>b.setFeedbackMode('everything'));
  const prev=b.read(b.CONFIG,{});
  try { b.write(b.CONFIG,{...prev}); b.setFeedbackMode('inbox'); assert.equal(b.feedbackMode(),'inbox'); b.setFeedbackMode('auto'); assert.equal(b.feedbackMode(),'auto'); }
  finally { b.write(b.CONFIG,prev); }
});

test('extractTodosFromNotes deduplicates, filters boilerplate, infers project, and paginates',()=>{
  const notes=[
    {
      id:'note-detox',
      title:'detox',
      body:[
        '- [ ] wildcard url block',
        '- [ ] wildcard   url   block',
        '- [x] already done item',
        '- [ ] 상태: 📥 대기중 | 프로젝트: focus_fence',
        '- [ ] 비고: OnlyChat 자동 큐 등록됨 · 순차 실행 대기',
        '- [ ] ────────────────────',
        '- [ ] add forest streak graph',
        '- [ ] wildcard url block'
      ].join('\n')
    },
    {
      id:'note-ff',
      title:'FF',
      body:[
        '- [ ] sync windows usage quota',
        '- [ ] add forest streak graph'
      ].join('\n')
    },
    {
      id:'note-rise',
      title:'risesync',
      body:'- [ ] guard location permission prompt'
    }
  ];

  const firstPage=b.extractTodosFromNotes(notes,{limit:2,offset:0});
  assert.equal(firstPage.noteCount,3);
  assert.equal(firstPage.totalRawTodos,7);
  assert.equal(firstPage.uniqueTodos,5);
  assert.equal(firstPage.returnedCount,2);
  assert.equal(firstPage.hasMore,true);
  assert.deepEqual(firstPage.countsByProject,{detox:2,focus_fence:2,risesync:1});
  assert.equal(firstPage.items[0].text,'wildcard url block');
  assert.equal(firstPage.items[0].duplicateCount,3);
  assert.deepEqual(firstPage.items[0].lineNumbers,[1,2,8]);
  assert.equal(firstPage.items[0].project,'detox');

  const secondPage=b.extractTodosFromNotes(notes,{limit:2,offset:2});
  assert.equal(secondPage.returnedCount,2);
  assert.equal(secondPage.hasMore,true);
  assert.deepEqual(secondPage.items.map(i=>i.project),['focus_fence','focus_fence']);

  const thirdPage=b.extractTodosFromNotes(notes,{limit:2,offset:4});
  assert.equal(thirdPage.returnedCount,1);
  assert.equal(thirdPage.hasMore,false);
  assert.deepEqual(thirdPage.items.map(i=>i.project),['risesync']);

  const detoxOnly=b.extractTodosFromNotes(notes,{project:'detox',query:'forest'});
  assert.equal(detoxOnly.uniqueTodos,1);
  assert.equal(detoxOnly.items[0].lineNumber,7);

  const withCheckedAndNoise=b.extractTodosFromNotes(notes,{onlyUnchecked:false,includeBoilerplate:true,dedupe:false,noteId:'note-detox',limit:20});
  assert.equal(withCheckedAndNoise.totalRawTodos,8);
  assert.equal(withCheckedAndNoise.uniqueTodos,8);
});

test('readLocalPlistNotes reads binary plist notes safely and omits unrelated keys',()=>{
  const missing=b.readLocalPlistNotes(path.join(temp,'does-not-exist.plist'));
  assert.equal(missing,null);

  const jsonSeed=path.join(temp,'seed.json');
  const binPlist=path.join(temp,'test.plist');
  fs.writeFileSync(jsonSeed,JSON.stringify({
    'flutter.bluecloud_token':'super-secret-token-must-never-leak',
    'flutter.for_ai_multi_notes_v1':JSON.stringify([
      {id:'n1',title:'detox',body:'- [ ] local task'}
    ])
  }));
  const conv=spawnSync('plutil',['-convert','binary1','-o',binPlist,jsonSeed],{encoding:'utf8'});
  assert.equal(conv.status,0);

  const loaded=b.readLocalPlistNotes(binPlist);
  assert.equal(loaded.source,'local');
  assert.equal(loaded.notes.length,1);
  assert.equal(loaded.notes[0].id,'n1');
  assert.equal(JSON.stringify(loaded).includes('super-secret-token'),false);
});

test('toggleForAiTodo enforces CAS expectedRevision, handles dedupeAllMatches, and verifies readback',async()=>{
  const credential=mockCredentialFile;
  const cached=require.cache[require.resolve(credential)],originalFetch=global.fetch;
  const previousConfig=b.read(b.CONFIG,{paired:false,enabled:false,scopes:[]});
  const pluginPath=path.join(b.DATA,'plugin.json'),previousPlugin=b.read(pluginPath,null);
  require.cache[require.resolve(credential)]={exports:{
    loadProjectEnv(){},hasAdminCredential(){return true;},
    adminBearer(){return {value:'test-session'};},
    applyAdminAuth(_url,headers){headers.Authorization='Bearer test-session';return headers;}
  }};
  b.write(b.CONFIG,{paired:true,enabled:false,scopes:['for_ai'],token:'paired-token'});
  b.write(pluginPath,{token:'paired-token'});

  let serverRevision=42;
  let serverNotes=[{
    id:'note_detox',
    title:'detox',
    body:[
      '- [ ] wildcard url block',
      '- [ ] fix login flow',
      '- [ ] fix login flow v2',
      '- [ ] wildcard url block',
      '- [x] already checked'
    ].join('\n'),
    attachments:[]
  }];
  const postPayloads=[];

  global.fetch=async(url,options={})=>{
    const parsed=new URL(String(url));
    if(parsed.pathname==='/api/auth/me') {
      return {ok:true,status:200,json:async()=>({user:{username:'testuser',cloudUserId:'cu_test_user_1'}})};
    }
    if(parsed.pathname==='/api/user/notes-sync') {
      if((options.method||'GET')==='GET') {
        return {ok:true,status:200,json:async()=>({ok:true,cloudUserId:'cu_test_user_1',revision:serverRevision,notes:serverNotes})};
      }
      if(options.method==='POST') {
        const body=JSON.parse(options.body);
        postPayloads.push(body);
        if(body.expectedRevision!==serverRevision) {
          return {ok:false,status:409,json:async()=>({ok:false,error:'revision_conflict'})};
        }
        serverRevision+=1;
        serverNotes=serverNotes.map(n=>n.id===body.notes[0].id?body.notes[0]:n);
        return {ok:true,status:200,json:async()=>({ok:true,cloudUserId:'cu_test_user_1',revision:serverRevision,notes:serverNotes})};
      }
    }
    throw new Error('unexpected request '+parsed.pathname);
  };

  try {
    b.invalidateNotesCache();
    // Ambiguous distinct lines
    await assert.rejects(
      b.toggleForAiTodo({noteId:'note_detox',matchText:'fix login'}),
      /여러 개입니다/
    );
    // Duplicate identical lines require dedupeAllMatches or lineNumber
    await assert.rejects(
      b.toggleForAiTodo({noteId:'note_detox',matchText:'wildcard url block'}),
      /dedupeAllMatches=true/
    );
    // Expected revision mismatch stops before POST
    await assert.rejects(
      b.toggleForAiTodo({noteId:'note_detox',matchText:'wildcard url block',dedupeAllMatches:true,expectedRevision:41}),
      /revision changed/
    );
    assert.equal(postPayloads.length,0);

    // Happy path toggling both duplicate lines with completionNote
    const res=await b.toggleForAiTodo({
      noteId:'note_detox',
      matchText:'wildcard url block',
      dedupeAllMatches:true,
      expectedRevision:42,
      completionNote:'verified'
    });
    assert.equal(res.updated,true);
    assert.equal(res.previousRevision,42);
    assert.equal(res.revision,43);
    assert.equal(res.toggledCount,2);
    assert.equal(postPayloads.length,1);
    assert.equal(postPayloads[0].expectedRevision,42);
    assert.equal(serverNotes[0].body.split('\n')[0],'- [x] wildcard url block (verified)');
    assert.equal(serverNotes[0].body.split('\n')[3],'- [x] wildcard url block (verified)');

    // Idempotent no-op when already in target state
    const noop=await b.toggleForAiTodo({noteId:'note_detox',lineNumber:5,checked:true});
    assert.equal(noop.updated,false);
    assert.equal(noop.alreadyInState,true);
    assert.equal(postPayloads.length,1);
  } finally {
    b.invalidateNotesCache();
    global.fetch=originalFetch;
    if(cached)require.cache[require.resolve(credential)]=cached;else delete require.cache[require.resolve(credential)];
    b.write(b.CONFIG,previousConfig);
    if(previousPlugin)b.write(pluginPath,previousPlugin);else fs.rmSync(pluginPath,{force:true});
  }
});
test('mirrors Blue Cloud token outside sandboxed container with 0600 mode and clears cleanly',()=>{
  assert.equal(b.mirrorBlueCloudToken(''),false);
  assert.equal(b.mirrorBlueCloudToken('tok-abc-123'),true);
  assert.equal(fs.statSync(b.BLUECLOUD_TOKEN_MIRROR).mode&0o777,0o600);
  assert.deepEqual(JSON.parse(fs.readFileSync(b.BLUECLOUD_TOKEN_MIRROR,'utf8')),{bluecloud_token:'tok-abc-123'});
  assert.equal(b.clearMirroredBlueCloudToken(),true);
  assert.equal(fs.existsSync(b.BLUECLOUD_TOKEN_MIRROR),false);
});
test('triageForAiTodos filters triaged items by default and toggleForAiTodo falls back on 429',async()=>{
  const tmpDir=fs.mkdtempSync(path.join(os.tmpdir(),'forai-triage-'));
  const triageFile=path.join(tmpDir,'triage.json');
  const notes=[
    {id:'note_detox',title:'detox',body:'- [ ] item one\n- [ ] item two\n- [ ] item three'}
  ];
  const initial=b.extractTodosFromNotes(notes,{triageFile});
  assert.equal(initial.uniqueTodos,3);
  const hash1=initial.items[0].itemHash;
  const hash2=initial.items[1].itemHash;
  const res=b.triageForAiTodos({
    items:[
      {itemHash:hash1,status:'done',note:'verified'},
      {itemHash:hash2,status:'blocked_external',reason:'needs_windows'}
    ],
    triageFile
  });
  assert.equal(res.updatedCount,2);
  const filtered=b.extractTodosFromNotes(notes,{triageFile});
  assert.equal(filtered.uniqueTodos,1);
  assert.equal(filtered.triagedFiltered,2);
  assert.equal(filtered.items[0].text,'item three');
  const withTriaged=b.extractTodosFromNotes(notes,{triageFile,includeTriaged:true});
  assert.equal(withTriaged.uniqueTodos,3);
  assert.equal(withTriaged.items[0].triageStatus,'done');

  // Test toggleForAiTodo 429 fallback
  const previousConfig=b.read(b.CONFIG,{});
  const pluginPath=path.join(b.DATA,'plugin.json');
  const previousPlugin=fs.existsSync(pluginPath)?b.read(pluginPath):null;
  try {
    b.write(b.CONFIG,{paired:true,enabled:false,token:'test',retryAt:Date.now()+60000,scopes:['detox']});
    b.write(pluginPath,{token:'test'});
    const fallback=await b.toggleForAiTodo({
      noteId:'note_detox',
      matchText:'item three',
      checked:true,
      completionNote:'429 fallback test',
      triageFile
    });
    assert.equal(fallback.updated,true);
    assert.equal(fallback.mode,'local_triage');
    assert.equal(fallback.syncedToCloud,false);
    const afterFallback=b.extractTodosFromNotes(notes,{triageFile});
    assert.equal(afterFallback.uniqueTodos,0);
  } finally {
    b.write(b.CONFIG,previousConfig);
    if(previousPlugin)b.write(pluginPath,previousPlugin);else fs.rmSync(pluginPath,{force:true});
    fs.rmSync(tmpDir,{recursive:true,force:true});
  }
});

test('postOnlyChatFeedback attaches low-cost routingProfile for plover_steno items',async()=>{
  const originalFetch=global.fetch;
  let capturedBody=null;
  global.fetch=async(_url,options={})=>{
    capturedBody=JSON.parse(options.body);
    return {ok:true,status:202,json:async()=>({ok:true,taskId:'forai_plover_1',project:'for_ai',status:'queued',duplicate:false})};
  };
  try {
    const res=await b.postOnlyChatFeedback(
      {id:'11111111-1111-4111-8111-111111111111',appId:'plover_steno',message:'튜터 질의 테스트'},
      'for_ai',
      {token:'tok-test'}
    );
    assert.equal(res.taskId,'forai_plover_1');
    assert.equal(capturedBody.accountRouterModelSelection,'qwen2.5:3b');
    assert.equal(capturedBody.routingProfile.profileId,'plover_steno_tutor_low_cost');
    assert.equal(capturedBody.routingProfile.onlyChatPort,8899);
    assert.equal(capturedBody.routingProfile.routerTarget,'aieb');
  } finally {
    global.fetch=originalFetch;
  }
});

test('postOnlyChatFeedback forwards per-task taskRouting and accountPriorityOrder to OnlyChat 8899',async()=>{
  const originalFetch=global.fetch;
  let capturedBody=null;
  global.fetch=async(_url,options={})=>{
    capturedBody=JSON.parse(options.body);
    return {ok:true,status:202,json:async()=>({ok:true,taskId:'forai_task_routing_1',project:'for_ai',status:'queued',duplicate:false})};
  };
  try {
    const res=await b.postOnlyChatFeedback(
      {
        id:'22222222-2222-4222-8222-222222222222',
        appId:'for_ai',
        message:'작업별 우선순위 전달 테스트',
        accountRouterModelSelection:'gpt-6-luna',
        accountPriorityOrder:['acc-backup','acc-primary'],
        taskRouting:{
          schemaVersion:1,
          defaultModel:'Gemini 4 Hydrogen',
          defaultEffort:'medium',
          routerPriorityRevision:7,
          onlyChatPort:8899
        }
      },
      'for_ai',
      {token:'tok-test'}
    );
    assert.equal(res.taskId,'forai_task_routing_1');
    assert.equal(capturedBody.accountRouterModelSelection,'gpt-6-luna');
    assert.deepEqual(capturedBody.accountPriorityOrder,['acc-backup','acc-primary']);
    assert.equal(capturedBody.taskRouting.routerPriorityRevision,7);
    assert.equal(capturedBody.taskRouting.onlyChatPort,8899);
  } finally {
    global.fetch=originalFetch;
  }
});
test('scan stays paused in agent mode or when onlychatPaused is true even if MCP paused is false',async()=>{
  const prevState=fs.readFileSync(process.env.FOR_AI_AUTO_STATE_FILE,'utf8');
  const prevConfig=fs.readFileSync(process.env.FOR_AI_AUTO_CONFIG_FILE,'utf8');
  const prevCfg=b.read(b.CONFIG,{});
  const originalFetch=global.fetch;
  let fetchCalls=0;
  global.fetch=async()=>{ fetchCalls++; throw new Error('should_not_fetch'); };
  try {
    b.write(b.CONFIG,{paired:true,enabled:true,scopes:['for_ai'],token:'tok-test'});
    // Case 1: MCP resumed (paused=false), onlychatPaused=false, but executionMode='agent'
    fs.writeFileSync(process.env.FOR_AI_AUTO_STATE_FILE,JSON.stringify({version:1,paused:false,onlychatPaused:false,updatedAtMs:2}));
    fs.writeFileSync(process.env.FOR_AI_AUTO_CONFIG_FILE,JSON.stringify({version:1,executionMode:'agent',updatedAtMs:2}));
    await b.scan();
    assert.equal(fetchCalls,0);
    // Case 2: executionMode='onlychat', MCP resumed (paused=false), but onlychatPaused=true
    fs.writeFileSync(process.env.FOR_AI_AUTO_STATE_FILE,JSON.stringify({version:1,paused:false,onlychatPaused:true,updatedAtMs:3}));
    fs.writeFileSync(process.env.FOR_AI_AUTO_CONFIG_FILE,JSON.stringify({version:1,executionMode:'onlychat',updatedAtMs:3}));
    await b.scan();
    assert.equal(fetchCalls,0);
  } finally {
    global.fetch=originalFetch;
    b.write(b.CONFIG,prevCfg);
    fs.writeFileSync(process.env.FOR_AI_AUTO_STATE_FILE,prevState);
    fs.writeFileSync(process.env.FOR_AI_AUTO_CONFIG_FILE,prevConfig);
  }
});

test('selah project is accepted consistently using explicit metadata while excluding incidental prose and deleted notes',()=>{
  const deletedId='3225a3ae-9385-46fc-bf2f-caccaf6e78c6';
  assert.ok(b.PROJECT_KEYS.includes('selah'));
  assert.ok(Object.hasOwn(b.PROJECTS,'selah'));
  assert.equal(b.projectFor({appId:'selah',message:'iOS 묵상 화면 버그'}),'selah');
  assert.equal(b.projectFor({appId:'for_ai',message:'[project:selah] iOS 묵상 버그'}),'selah');
  assert.equal(b.projectFor({appId:'for_ai',message:'[새 For AI 작업 요청]\nSelah 앱처럼 UI 개선해줘'}),'for_ai');
  assert.equal(b.trusted({appId:'selah',accountMeta:{username:'testuser',cloudUserId:'cu_test_user_1'}}),true);
  assert.equal(b.trusted({appId:'selah',deleteRequested:true,accountMeta:{username:'testuser',cloudUserId:'cu_test_user_1'}}),false);

  const prevJournal=b.read(b.JOURNAL,{});
  try {
    const fbId='44444444-5555-4666-8777-888888888888';
    b.write(b.JOURNAL,{[fbId]:{id:fbId,project:'selah',status:'queued',triaged:false,createdAt:'2026-12-14T00:00:00Z'}});
    const q=b.feedbackQueue('selah',20);
    assert.equal(q.project,'selah');
    assert.equal(q.total,1);
    assert.equal(q.requests[0].id,fbId);
  } finally {
    b.write(b.JOURNAL,prevJournal);
  }

  const notes=[
    {
      id:'note-selah-explicit',
      title:'iOS 묵상 피드백',
      body:'- **대상 앱**: `selah`\n## 📱 iOS 할 일 [iOS]\n- [ ] 본문 폰트 크기 조절 수정',
      updatedAt:'2026-12-14T01:00:00Z'
    },
    {
      id:'note-selah-tag',
      title:'모바일 요청',
      body:'[project:selah]\n- [ ] 오디오 이어듣기 버그 수정',
      updatedAt:'2026-12-14T01:30:00Z'
    },
    {
      id:'note-aieb-related',
      title:'AIEB',
      body:'- **대상 앱**: `aieb` (연관: `for_ai`, `selah`)\n- [ ] 설교 회상 퀴즈 연동',
      updatedAt:'2026-12-14T02:00:00Z'
    },
    {
      id:'note-prose-only',
      title:'일반 메모',
      body:'- [ ] Selah 앱에서 봤던 폰트 참고\n---\n## 📝 원문 (보존)\n```text\n[project:selah]\n```',
      updatedAt:'2026-12-14T03:00:00Z'
    },
    {
      id:deletedId,
      title:'Selah 삭제된 메모',
      body:'- **대상 앱**: `selah`\n- [ ] 삭제된 항목은 나오면 안됨',
      updatedAt:'2026-12-10T00:00:00Z'
    },
    {
      id:'note-selah-deleted-at',
      title:'Selah deletedAt',
      deletedAt:'2026-12-11T00:00:00Z',
      body:'- **대상 앱**: `selah`\n- [ ] deletedAt 항목'
    }
  ];

  const selahTodos=b.extractTodosFromNotes(notes,{
    project:'selah',
    deletedIds:[{id:deletedId,deletedAt:'2026-12-12T00:00:00Z'}],
    triageFile:null
  });
  assert.equal(selahTodos.noteCount,4);
  assert.deepEqual(
    selahTodos.items.map(i=>i.noteId),
    ['note-selah-explicit','note-selah-tag','note-aieb-related']
  );
  assert.equal(selahTodos.items[0].project,'selah');
  assert.equal(selahTodos.items[1].project,'selah');
  assert.equal(selahTodos.items[2].project,'other');
  assert.deepEqual(selahTodos.items[2].relatedProjects,['for_ai','selah']);

  // Also verify readLocalPlistNotes excludes tombstoned deleted notes
  const jsonSeed=path.join(temp,'selah-plist-seed.json');
  const binPlist=path.join(temp,'selah-test.plist');
  fs.writeFileSync(jsonSeed,JSON.stringify({
    'flutter.for_ai_multi_notes_v1':JSON.stringify([notes[0],notes[4]]),
    'flutter.for_ai_deleted_notes_v1':JSON.stringify([{id:deletedId,deletedAt:'2026-12-12T00:00:00Z'}])
  }));
  const conv=spawnSync('plutil',['-convert','binary1','-o',binPlist,jsonSeed],{encoding:'utf8'});
  assert.equal(conv.status,0);
  const loaded=b.readLocalPlistNotes(binPlist);
  assert.deepEqual(loaded.notes.map(n=>n.id),['note-selah-explicit']);
});

test('extractTodosFromNotes ignores checkbox-prefixed Auto FOR AI footer banner and metadata lines',()=>{
  const notes=[
    {
      id:'note-footer-noise',
      title:'[For AI 로그인 경합과 팝업 회귀 검증]',
      body:[
        '- [ ] 실제 검증할 할 일',
        '- [ ] ─── 🤖 Auto FOR AI 처리 현황 ───',
        '- [ ] [Auto FOR AI 상태] Mac 대기',
        '- [ ] 상태: ⏸️ 대기',
        '- [ ] 모델/실행: gpt-5.4',
        '- [ ] 비고: OnlyChat 자동 실행 중 (run:f6621d3d)',
        '- [ ] 마지막 업데이트: 2026-12-14',
        '- [ ] 처리 시각: 14:00',
        '- [ ] ───'
      ].join('\n')
    }
  ];
  const res=b.extractTodosFromNotes(notes,{triageFile:null});
  assert.equal(res.uniqueTodos,1);
  assert.equal(res.items[0].text,'실제 검증할 할 일');
});

test('postOnlyChatFeedback re-checks aieb account-chain, applies priority/fallback/recovery, and retries on 429',async()=>{
  const originalFetch=global.fetch;
  try {
    if(fs.existsSync(b.ACCOUNT_CHAIN_RESOLUTIONS_FILE)) fs.unlinkSync(b.ACCOUNT_CHAIN_RESOLUTIONS_FILE);
  } catch {}
  let rank1AuthRequired=true;
  let failPrimaryAtRuntime=false;
  const postedPayloads=[];
  global.fetch=async(url,options)=>{
    const u=String(url);
    if(u==='http://127.0.0.1:18880/api/v1/account-chain') {
      return {
        ok:true,
        status:200,
        json:async()=>({
          revision:120,
          thresholdPercent:10,
          accounts:[
            {
              id:'acc-primary',
              rank:1,
              enabled:true,
              provider:'chatgpt-plan',
              model:'gpt-6-luna',
              remainingPercent:null,
              availability:rank1AuthRequired ? 'authentication_required' : 'available'
            },
            {
              id:'acc-backup',
              rank:2,
              enabled:true,
              provider:'antigravity-cli',
              model:'gemini-4-hydrogen-medium',
              remainingPercent:80,
              availability:'available'
            }
          ]
        })
      };
    }
    if(u==='http://127.0.0.1:8899/api/integrations/for-ai/feedback') {
      const body=JSON.parse(options.body);
      postedPayloads.push(body);
      if(failPrimaryAtRuntime && body.accountRouterModelSelection==='gpt-6-luna') {
        return {
          ok:false,
          status:429,
          json:async()=>({ok:false,errorCode:'quota_limited',error:'Quota limited'})
        };
      }
      return {ok:true,status:202,json:async()=>({ok:true,taskId:'forai_chain_1',project:body.project,status:'queued'})};
    }
    return {ok:false,status:404,json:async()=>({ok:false})};
  };
  try {
    // 1) Rank 1 authentication_required -> falls back to Rank 2
    const item={
      id:'11111111-2222-4333-8444-555555555555',
      appId:'for_ai',
      message:'Check account chain fallback',
      accountRouterModelSelection:'gpt-6-luna',
      accountPriorityOrder:['acc-primary','acc-backup'],
      taskRouting:{
        configuredAccountRouterModelSelection:'gpt-6-luna',
        accountRouterModelSelection:'gpt-6-luna',
        enableAccountFallback:true,
        autoRecoverPrimaryAccount:true
      }
    };
    await b.postOnlyChatFeedback(item,'for_ai',{token:'paired-token'});
    assert.equal(postedPayloads[0].accountRouterModelSelection,'gemini-4-hydrogen-medium');
    assert.equal(postedPayloads[0].selectedAccountId,'acc-backup');
    assert.equal(postedPayloads[0].taskRouting.selectedAccountId,'acc-backup');
    assert.equal(postedPayloads[0].taskRouting.configuredAccountRouterModelSelection,'gpt-6-luna');
    assert.equal(postedPayloads[0].selectedRoute.isFallback,true);
    assert.equal(postedPayloads[0].selectedRoute.accountId,'acc-backup');

    // 2) Rank 1 recovers while autoRecoverPrimaryAccount=false -> stays sticky on acc-backup
    rank1AuthRequired=false;
    await b.postOnlyChatFeedback({
      ...item,
      id:'22222222-2222-4333-8444-555555555555',
      taskRouting:{...item.taskRouting,autoRecoverPrimaryAccount:false}
    },'for_ai',{token:'paired-token'});
    assert.equal(postedPayloads[1].accountRouterModelSelection,'gemini-4-hydrogen-medium');
    assert.equal(postedPayloads[1].selectedRoute.reason,'fallback_sticky_auto_recover_disabled');

    // 3) autoRecoverPrimaryAccount=true -> recovers to primary rank
    await b.postOnlyChatFeedback({
      ...item,
      id:'33333333-2222-4333-8444-555555555555',
      taskRouting:{...item.taskRouting,autoRecoverPrimaryAccount:true}
    },'for_ai',{token:'paired-token'});
    assert.equal(postedPayloads[2].accountRouterModelSelection,'gpt-6-luna');
    assert.equal(postedPayloads[2].selectedRoute.recovered,true);
    assert.equal(postedPayloads[2].selectedRoute.reason,'recovered_to_primary_rank');

    // 4) Runtime 429 on primary -> retries once with backup account
    failPrimaryAtRuntime=true;
    await b.postOnlyChatFeedback({
      ...item,
      id:'44444444-2222-4333-8444-555555555555'
    },'for_ai',{token:'paired-token'});
    assert.equal(postedPayloads[3].accountRouterModelSelection,'gpt-6-luna');
    assert.equal(postedPayloads[4].accountRouterModelSelection,'gemini-4-hydrogen-medium');
    assert.equal(postedPayloads[4].selectedRoute.isFallback,true);

    // 5) enableAccountFallback=false when rank 1 is auth_required -> allUnavailable
    rank1AuthRequired=true;
    failPrimaryAtRuntime=false;
    await b.postOnlyChatFeedback({
      ...item,
      id:'55555555-2222-4333-8444-555555555555',
      taskRouting:{...item.taskRouting,enableAccountFallback:false}
    },'for_ai',{token:'paired-token'});
    assert.equal(postedPayloads[5].selectedRoute.allUnavailable,true);
    assert.equal(postedPayloads[5].selectedRoute.reason,'fallback_disabled_authentication_required');
  } finally {
    global.fetch=originalFetch;
    try {
      if(fs.existsSync(b.ACCOUNT_CHAIN_RESOLUTIONS_FILE)) fs.unlinkSync(b.ACCOUNT_CHAIN_RESOLUTIONS_FILE);
    } catch {}
  }
});
