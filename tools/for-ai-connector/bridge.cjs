#!/usr/bin/env node
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const crypto = require('node:crypto');
const {spawnSync} = require('node:child_process');
const readline = require('node:readline');
const http = require('node:http');
const ROOT = process.env.FOR_AI_ROOT || path.resolve(__dirname, '../..');
const DATA = process.env.FOR_AI_CONNECTOR_DATA || path.join(os.homedir(), 'Library/Containers/com.rogan.memosquare/Data/Library/Application Support/com.rogan.memosquare/Connector');
const DEFAULT_PLIST_PATH = process.env.FOR_AI_PLIST_PATH || path.join(os.homedir(), 'Library/Containers/com.rogan.memosquare/Data/Library/Preferences/com.rogan.memosquare.plist');
const CONFIG = path.join(DATA, 'connection.json');
const JOURNAL = path.join(DATA, 'requests.json');
const TODO_TRIAGE_FILE = process.env.FOR_AI_TODO_TRIAGE_FILE || path.join(DATA, 'todo-triage.json');
const ONLY_CHAT_DATA_DIR = process.env.FOR_AI_ONLY_CHAT_DATA_DIR || path.join(os.homedir(), '.my-codex');
const ONLY_CHAT_CONNECTION_FILE = path.join(ONLY_CHAT_DATA_DIR, 'for-ai-connector.json');
const ACCOUNT_CHAIN_RESOLUTIONS_FILE = path.join(DATA, 'account-chain-resolutions.json');
const AIEB_API = (process.env.FOR_AI_AIEB_API || 'http://127.0.0.1:18880').replace(/\/+$/, '');
const AUTOMATIC_ROUTER_MODEL = '자동 (Router 최적 선택)';
const BLUECLOUD_TOKEN_MIRROR = process.env.FOR_AI_BLUECLOUD_TOKEN_MIRROR || path.join(os.homedir(), 'Library/Application Support/For_AI/bluecloud_token.json');
const SYNC_ONLY_CHAT = process.env.FOR_AI_CONNECTOR_SYNC_ONLY_CHAT === '1' || !process.env.FOR_AI_CONNECTOR_DATA;
const PROJECTS_CONFIG_FILE = process.env.FOR_AI_PROJECTS_FILE || path.join(os.homedir(), '.config/for-ai/projects.json');
function loadProjectsMap() {
  const base = {
    for_ai: ROOT,
    detox: null,
    errand_radar: null,
    pomodoro: null,
    everytime_reminder: null,
    focus_fence: null,
    risesync: null,
    threef_browser: null,
    only_chat: null,
    secom: null,
    selah: null
  };
  try {
    if (fs.existsSync(PROJECTS_CONFIG_FILE)) {
      const parsed = JSON.parse(fs.readFileSync(PROJECTS_CONFIG_FILE, 'utf8'));
      if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
        for (const [k, v] of Object.entries(parsed)) {
          if (typeof v === 'string' && v.trim()) base[k] = v.trim();
        }
      }
    }
  } catch {}
  if (process.env.FOR_AI_PROJECTS_JSON) {
    try {
      const envParsed = JSON.parse(process.env.FOR_AI_PROJECTS_JSON);
      if (envParsed && typeof envParsed === 'object' && !Array.isArray(envParsed)) {
        for (const [k, v] of Object.entries(envParsed)) {
          if (typeof v === 'string' && v.trim()) base[k] = v.trim();
        }
      }
    } catch {}
  }
  return base;
}
const PROJECTS = loadProjectsMap();
const PROJECT_KEYS = Object.keys(PROJECTS);
function hasProject(slug) {
  return typeof slug === 'string' && Object.hasOwn(PROJECTS, slug);
}
// Feedback inbox appId -> For AI project. for_ai/errand_radar keep the original strict
// developerIntent gate; the others are the owner's own apps (same Blue Cloud account only).
const APP_PROJECT = {
  for_ai: 'for_ai',
  detox: 'detox',
  errand_radar: 'errand_radar',
  pomodoro: 'pomodoro',
  pomodoro_desktop: 'pomodoro',
  moa: 'detox',
  everytime_reminder: 'everytime_reminder',
  focus_fence: 'focus_fence',
  risesync: 'risesync',
  threef_browser: 'threef_browser',
  only_chat: 'only_chat',
  secom: 'secom',
  selah: 'selah'
};
const OWNER_APP_IDS = Object.keys(APP_PROJECT).filter(id=>id!=='for_ai' && id!=='errand_radar');
const FEEDBACK_MODES = ['auto','inbox'];
const MODE_FILE = path.join(ONLY_CHAT_DATA_DIR, 'for-ai-feedback-mode.json');
function feedbackMode() {
  // A mode chosen in Only Chat (any user of this Mac) overrides the connector default.
  if(SYNC_ONLY_CHAT) { try { const m=JSON.parse(fs.readFileSync(MODE_FILE,'utf8')).mode; if(FEEDBACK_MODES.includes(m)) return m; } catch {} }
  const m=config().feedbackMode; return FEEDBACK_MODES.includes(m) ? m : 'auto';
}
function setFeedbackMode(mode) {
  if(!FEEDBACK_MODES.includes(mode)) throw Error('feedback mode는 auto 또는 inbox만 가능합니다.');
  const c=config(); writeConfig({...c,feedbackMode:mode});
  if(SYNC_ONLY_CHAT) { fs.mkdirSync(ONLY_CHAT_DATA_DIR,{recursive:true,mode:0o700}); write(MODE_FILE,{mode,updatedAt:new Date().toISOString()}); }
  return state();
}
const API = (process.env.FOR_AI_API_BASE || 'https://brainwire-f2gf.onrender.com').replace(/\/+$/, '');
const ONLY_CHAT_API = process.env.FOR_AI_ONLY_CHAT_API || 'http://127.0.0.1:8899';
function credentialFilePath() {
  return process.env.FOR_AI_ADMIN_CREDENTIAL_FILE || path.join(os.homedir(), '.config/for-ai/admin-credential.js');
}
function loadCredentialHelper() {
  const filePath = credentialFilePath();
  let auth;
  try { auth = require(filePath); } catch {
    throw Error('Blue Cloud 인증 모듈을 찾을 수 없습니다. FOR_AI_ADMIN_CREDENTIAL_FILE을 설정하거나 For AI 앱에서 로그인하세요.');
  }
  if (typeof auth?.loadProjectEnv === 'function') auth.loadProjectEnv();
  return auth;
}
function expectedCloudIdentity(c = config()) {
  const id = c?.cloudIdentity;
  if (id && typeof id.username === 'string' && id.username && typeof id.cloudUserId === 'string' && id.cloudUserId) {
    return { username: id.username, cloudUserId: id.cloudUserId };
  }
  const envUser = (process.env.FOR_AI_CLOUD_USERNAME || '').trim();
  const envId = (process.env.FOR_AI_CLOUD_USER_ID || '').trim();
  if (envUser && envId) return { username: envUser, cloudUserId: envId };
  return null;
}
function read(file, fallback) { try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch(e) { if(e.code === 'ENOENT') return fallback; throw e; } }
function write(file, value) {
  fs.mkdirSync(path.dirname(file), {recursive:true, mode:0o700});
  const tmp = file + '.' + process.pid + '.tmp';
  const fd = fs.openSync(tmp, 'w', 0o600);
  try { fs.writeFileSync(fd, JSON.stringify(value, null, 2)); fs.fsyncSync(fd); } finally { fs.closeSync(fd); }
  fs.renameSync(tmp, file);
  fs.chmodSync(file, 0o600);
}
function syncOnlyChatConnection(value, targetDir=ONLY_CHAT_DATA_DIR) {
  if (!SYNC_ONLY_CHAT && targetDir === ONLY_CHAT_DATA_DIR) return false;
  fs.mkdirSync(targetDir, {recursive:true, mode:0o700});
  const dir = fs.lstatSync(targetDir);
  if (!dir.isDirectory() || dir.isSymbolicLink() || (dir.mode & 0o077)!==0 || dir.uid!==process.getuid()) {
    throw Error('Only Chat data directory is not private');
  }
  const scopes=Array.isArray(value?.scopes)?value.scopes.filter(scope=>PROJECT_KEYS.includes(scope)):[];
  const identity=value?.cloudIdentity;
  const isTempRateLimitBackoff = value?.paired === true && value?.enabled === false && Number(value?.retryAt || 0) > Date.now();
  const snapshot={version:1,paired:value?.paired===true,enabled:value?.enabled===true || isTempRateLimitBackoff,
    ...(isTempRateLimitBackoff ? {rateLimitedBackoff:true} : {}),
    scopes,
    ...(typeof value?.token==='string'&&/^[a-f0-9]{64}$/i.test(value.token)?{token:value.token}:{}),
    ...(identity&&typeof identity.cloudUserId==='string'&&typeof identity.username==='string'
      ?{cloudIdentity:{username:identity.username,cloudUserId:identity.cloudUserId}}:{})};
  write(path.join(targetDir,'for-ai-connector.json'),snapshot);
  return true;
}
function writeConfig(value) {
  write(CONFIG,value);
  syncOnlyChatConnection(value);
}
function sanitizeRow(row) {
  if(!row || typeof row !== 'object') return row;
  const {message:_m, body:_b, prompt:_p, content:_c, preview:_pr, ...safe} = row;
  return safe;
}
function config() { return read(CONFIG, {enabled:false, scopes:[], paired:false}); }
function formatKstTimestamp(timestamp) {
  if (!Number.isFinite(timestamp) || timestamp <= 0) return null;
  const fields = Object.fromEntries(new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Asia/Seoul', year: 'numeric', month: '2-digit', day: '2-digit',
    hour: '2-digit', minute: '2-digit', second: '2-digit', hourCycle: 'h23'
  }).formatToParts(new Date(timestamp)).map(part => [part.type, part.value]));
  return `${fields.year}-${fields.month}-${fields.day}T${fields.hour}:${fields.minute}:${fields.second}+09:00`;
}
function safeFailureCount(value) {
  return Number.isSafeInteger(value) && value >= 0 ? value : null;
}
function state() {
  const c = config();
  return {paired:!!c.paired, enabled:!!c.enabled, scopes:c.scopes, deviceId:c.deviceId || null, account:c.cloudIdentity?.username || null,
    accountVerified:!!c.cloudIdentity, accountVerifiedAt:c.cloudIdentity?.verifiedAt || null,
    lastCheck:c.lastCheck || null, error:c.error || null,
    retryAtKST:formatKstTimestamp(c.retryAt), serverFailureCount:safeFailureCount(c.serverFailureCount),
    rateLimitFailureCount:safeFailureCount(c.rateLimitFailureCount), projects:PROJECTS, feedbackMode:feedbackMode(),
    requests:Object.values(read(JOURNAL, {})).slice(-20).reverse().map(sanitizeRow),
    guide:['1. Mac에서 연결 코드 만들기', '2. 기존 For AI 연결 플러그인에서 $for-ai-connect 코드로 페어링',
      '3. Only Chat을 실행하고 피드백 관리자 세션을 확인', '4. Mac에서 자동 수신 켜기',
      '5. iPhone에서 Blue Cloud 작업을 보내고 Only Chat 처리 상태 확인']};
}
function feedbackQueue(project, maxResults=100) {
  if(project !== undefined && !hasProject(project)) throw Error('허용되지 않은 프로젝트입니다.');
  if(!Number.isInteger(maxResults) || maxResults<1 || maxResults>100) throw Error('maxResults는 1~100이어야 합니다.');
  const all=Object.values(read(JOURNAL,{}))
    .filter(row=>row && typeof row==='object' && row.triaged!==true
      && /^[0-9a-f-]{36}$/i.test(row.feedbackId || row.id || '')
      && (!project || row.project===project))
    .map(row=>{
      const status=typeof row.status==='string' && /^[a-z][a-z0-9_-]{0,39}$/.test(row.status) ? row.status : null;
      const receiptStatus=typeof row.receiptStatus==='string' && /^[a-z][a-z0-9_-]{0,39}$/.test(row.receiptStatus) ? row.receiptStatus : null;
      const resolved=row.accepted===true
        ? resolveTerminalFailureDiagnostics({
            mappedStatus:status || mapReceiptStatus(receiptStatus),
            failureDiagnostic:row.failureDiagnostic,
            errorCode:row.remoteErrorCode || row.errorCode,
            outcomeCode:row.outcomeCode
          })
        : {failureDiagnostic:safeFailureDiagnostic(row.failureDiagnostic),errorCode:safeReceiptErrorCode(row.remoteErrorCode,row.errorCode)};
      return {
        id:row.feedbackId || row.id,
        project:hasProject(row.project) ? row.project : 'unknown',
        status,
        receiptStatus,
        accepted:row.accepted===true,
        triaged:false,
        retryable:row.retryable===true,
        attempts:Number.isInteger(row.attempts) ? row.attempts : null,
        createdAt:typeof row.createdAt==='string' && Number.isFinite(Date.parse(row.createdAt)) ? row.createdAt : null,
        updatedAt:typeof row.updatedAt==='string' && Number.isFinite(Date.parse(row.updatedAt)) ? row.updatedAt : null,
        ...(resolved.errorCode?{errorCode:resolved.errorCode}:{}),
        ...(resolved.failureDiagnostic?{failureDiagnostic:resolved.failureDiagnostic}:{})
      };
    })
    .sort((a,b)=>(Date.parse(a.createdAt||'')||Number.MAX_SAFE_INTEGER)-(Date.parse(b.createdAt||'')||Number.MAX_SAFE_INTEGER));
  const c=config();
  return {paired:!!c.paired,enabled:!!c.enabled,feedbackMode:feedbackMode(),project:project||null,
    total:all.length,returned:Math.min(all.length,maxResults),hasMore:all.length>maxResults,requests:all.slice(0,maxResults)};
}
function newCode(scopes) {
  if(!Array.isArray(scopes) || !scopes.length || scopes.some(s=>!hasProject(s))) throw Error('허용할 프로젝트를 선택하세요.');
  const code=crypto.randomBytes(16).toString('hex');
  const c=config();
  c.pending={hash:crypto.createHash('sha256').update(code).digest('hex'), expires:Date.now()+300000, scopes, attempts:0, deviceId:c.deviceId || null};
  write(CONFIG,c);
  return {code, expiresAt:c.pending.expires, scopes};
}
function setDeviceId(deviceId) {
  if(!/^[0-9a-f-]{36}$/i.test(deviceId || '')) throw Error('유효한 For AI 기기 ID가 필요합니다.');
  writeConfig({...config(),deviceId});
  return {deviceId};
}
function connect(code) {
  const c=config(); const p=c.pending;
  if(!p || p.expires<Date.now() || p.attempts>=5) throw Error('연결 코드가 만료됐습니다. Mac 앱에서 다시 만들어 주세요.');
  p.attempts++; write(CONFIG,c);
  const hash=crypto.createHash('sha256').update(String(code)).digest();
  if(!crypto.timingSafeEqual(hash, Buffer.from(p.hash,'hex'))) throw Error('연결 코드가 일치하지 않습니다.');
  c.scopes=p.scopes; c.deviceId=p.deviceId || c.deviceId || null; c.paired=true; c.enabled=false; c.token=crypto.randomBytes(32).toString('hex'); delete c.pending;delete c.retryAt;
  write(path.join(DATA,'plugin.json'), {token:c.token}); writeConfig(c);
  return {paired:true, scopes:c.scopes, next:'Mac 앱에서 자동 수신을 켜세요. 언제든 중지하거나 연결을 해제할 수 있습니다.'};
}
function authorize() {
  const c=config(); const p=read(path.join(DATA,'plugin.json'),{});
  if(!c.paired || !p.token || p.token!==c.token) throw Error('먼저 Mac 앱의 일회용 코드로 연결하세요.');
  return c;
}
function projectFor(item) {
  const message=String(item?.message || '');
  const explicit=message.match(/\[project:([a-z0-9_-]+)\]/i);
  if(explicit) {
    const slug=normalizeProjectSlug(explicit[1]);
    if(slug && hasProject(slug)) return slug;
  }
  const explicitField=normalizeProjectSlug(item?.project || item?.primaryApp);
  if(explicitField && hasProject(explicitField)) return explicitField;
  if(OWNER_APP_IDS.includes(item?.appId)) return APP_PROJECT[item.appId];
  if(/\bfocus[_-]?fence\b|포커스\s*펜스|4vpnblocker/i.test(message) || item?.appId==='focus_fence') return 'focus_fence';
  if(/\brisesync\b|라이즈\s*싱크|기상\s*알람/i.test(message) || item?.appId==='risesync') return 'risesync';
  if(/\b3f\s*(?:browser|브라우저)\b|\bthreef[_-]?browser\b/i.test(message) || item?.appId==='threef_browser') return 'threef_browser';
  if(/\bonly[_ -]?chat\b|온리\s*챗/i.test(message) || item?.appId==='only_chat') return 'only_chat';
  if(/\bsecom\b|세콤/i.test(message) || item?.appId==='secom') return 'secom';
  if(/\berrand[_-]?radar\b|챙겨줘/i.test(message) || item?.appId==='errand_radar') return 'errand_radar';
  if(/\bdetox\b|디톡스|package:isle\//i.test(message)) return 'detox';
  if(/\beverytime[_-]?reminder\b|수업\s*알리미/i.test(message) || item?.appId==='everytime_reminder') return 'everytime_reminder';
  return 'for_ai';
}
function trusted(item, c = config()) {
  const expected = expectedCloudIdentity(c);
  if(!expected) return false;
  return Boolean(item
    && item.accountMeta?.username===expected.username
    && item.accountMeta?.cloudUserId===expected.cloudUserId
    && !item.deleteRequested
    && (((item.appId==='for_ai' || item.appId==='errand_radar') && item.developerIntent===true)
      || OWNER_APP_IDS.includes(item.appId)));
}
function targetsThisDevice(item, c={}) {
  const target=String(item?.message || '').match(/\[device:([0-9a-f-]{36})\]/i)?.[1];
  return !!target && !!c?.deviceId && target.toLowerCase()===String(c.deviceId).toLowerCase();
}
function routeFor(item, c={}) {
  if(item?.appId!=='for_ai' && item?.appId!=='errand_radar' && !OWNER_APP_IDS.includes(item?.appId)) return 'ignore';
  const target=String(item?.message || '').match(/\[device:([0-9a-f-]{36})\]/i)?.[1];
  if(!target) return 'device';
  return c?.deviceId && target.toLowerCase()===String(c.deviceId).toLowerCase() ? 'device' : 'other_device';
}
function launchMoasis(appPath=process.env.FOR_AI_MOASIS_APP || path.join(os.homedir(), 'Applications/M-Oasis.app'), run=spawnSync) {
  const result=run('/usr/bin/open',['-gj',appPath],{encoding:'utf8',stdio:'ignore'});
  if(result.error || result.status!==0) throw Error('M-Oasis를 백그라운드로 시작하지 못했습니다. 설치된 앱 경로와 서명을 확인하세요.');
  return true;
}
function mirrorBlueCloudToken(token) {
  const clean=typeof token==='string'?token.trim():'';
  if(!clean) return false;
  try {
    const dir=path.dirname(BLUECLOUD_TOKEN_MIRROR);
    fs.mkdirSync(dir,{recursive:true,mode:0o700});
    const tmp=path.join(dir,`.bluecloud_token.${process.pid}.tmp`);
    const fd=fs.openSync(tmp,'w',0o600);
    try { fs.writeFileSync(fd, JSON.stringify({bluecloud_token:clean})); fs.fsyncSync(fd); } finally { fs.closeSync(fd); }
    fs.renameSync(tmp, BLUECLOUD_TOKEN_MIRROR);
    fs.chmodSync(BLUECLOUD_TOKEN_MIRROR, 0o600);
    return true;
  } catch { return false; }
}
function clearMirroredBlueCloudToken() {
  try { fs.unlinkSync(BLUECLOUD_TOKEN_MIRROR); return true; } catch { return false; }
}
async function linkedCloudSession() {
  authorize();
  const auth=loadCredentialHelper();
  const bearer=auth.adminBearer();if(!bearer)throw Error('재사용할 Blue Cloud 로그인 세션이 없습니다.');
  const result=await api('/api/auth/me');const user=result.user || result;
  if(!user?.username || !user?.cloudUserId) throw Error('연결 계정 정보를 확인할 수 없습니다.');
  const expected=expectedCloudIdentity();
  if(expected && (user.username!==expected.username || user.cloudUserId!==expected.cloudUserId))throw Error('연결 계정이 일치하지 않습니다.');
  const identity={username:user.username,cloudUserId:user.cloudUserId,verifiedAt:new Date().toISOString()};
  writeConfig({...config(),cloudIdentity:identity});
  mirrorBlueCloudToken(bearer.value);
  return {token:bearer.value,user:identity};
}
function rateLimitKey(endpoint) { return new URL(endpoint,API).pathname; }
function recordRateLimit(response,endpoint) {
  const current=config(), key=rateLimitKey(endpoint);
  const failures=current.rateLimitKey===key?Math.max(0,Number(current.rateLimitFailureCount)||0):0;
  const retry=response.headers?.get?.('retry-after');
  const parsed=retry&&/^\d+$/.test(retry)?Number(retry)*1000:Date.parse(retry||'')-Date.now();
  const fallback=Math.min(4*60*60*1000,15*60*1000*(2**Math.min(failures,4)));
  const delay=Math.max(Number.isFinite(parsed)&&parsed>0?parsed:0,fallback);
  writeConfig({...current,enabled:false,retryAt:Date.now()+delay,rateLimitKey:key,
    rateLimitFailureCount:failures+1,error:'Blue Cloud HTTP429 · 요청 제한 해제 시각까지 대기합니다.'});
  return delay;
}
function clearRateLimitForEndpoint(endpoint) {
  const current=config();
  if(current.rateLimitKey!==rateLimitKey(endpoint)||!current.rateLimitFailureCount) return false;
  delete current.rateLimitKey;
  delete current.rateLimitFailureCount;
  if(/^Blue Cloud HTTP429/.test(current.error||'')) delete current.error;
  writeConfig(current);
  return true;
}
async function api(endpoint, method='GET', body) {
  const waiting=config().retryAt;
  if(waiting>Date.now()){const error=Error('Blue Cloud HTTP 429');error.retryAfterMs=waiting-Date.now();throw error;}
  const auth=loadCredentialHelper();
  if(!auth.hasAdminCredential()) throw Error('Blue Cloud 관리자 연결을 확인하세요.');
  const url=new URL(endpoint,API); const headers=auth.applyAdminAuth(url,{'Content-Type':'application/json'});
  const response=await fetch(url,{method,headers,body:body?JSON.stringify(body):undefined,signal:AbortSignal.timeout(15000)});
  if(!response.ok) {
    const error=Error('Blue Cloud HTTP '+response.status);
    if(response.status===429) error.retryAfterMs=recordRateLimit(response,url.pathname);
    else if(response.status>=500 && response.status<=599){
      const c=config();
      const failures=Math.max(0,Number(c.serverFailureCount)||0);
      const fallback=Math.min(4*60*60*1000,60*1000*(2**Math.min(failures,8)));
      const retry=response.headers?.get?.('retry-after');
      const serverDelay=retry && /^\d+$/.test(retry)?Number(retry)*1000:Date.parse(retry || '')-Date.now();
      error.retryAfterMs=Math.max(60*1000,Number.isFinite(serverDelay)?serverDelay:fallback);
      writeConfig({...c,enabled:false,retryAt:Date.now()+error.retryAfterMs,serverFailureCount:failures+1,
        error:'Blue Cloud HTTP '+response.status+' · 자동 재시도 전 대기 중입니다.'});
    }
    throw error;
  }
  const result=await response.json(); if(result.ok===false) throw Error('Blue Cloud 요청 거절');
  clearRateLimitForEndpoint(url.pathname);
  const c=config();
  const hadBackoff=Boolean(c.serverFailureCount);
  if(c.serverFailureCount){delete c.serverFailureCount;if(/^Blue Cloud HTTP 5\d\d/.test(c.error || ''))delete c.error;}
  if(hadBackoff) writeConfig(c);
  return result;
}
async function forAiNotesRequest(method, token, body) {
  const waiting=config().retryAt;
  if(waiting>Date.now()) throw Error('Blue Cloud 요청 제한 대기 중입니다.');
  const endpoint='/api/user/notes-sync';
  const response=await fetch(new URL(endpoint,API),{
    method,
    headers:{Authorization:'Bearer '+token,...(body?{'Content-Type':'application/json'}:{})},
    body:body?JSON.stringify(body):undefined,
    signal:AbortSignal.timeout(30000)
  });
  if(response.status===429) recordRateLimit(response,endpoint);
  if(!response.ok) throw Error('For AI notes HTTP '+response.status);
  clearRateLimitForEndpoint(endpoint);
  const result=await response.json();
  const expected=expectedCloudIdentity();
  if(result.ok===false || (expected && result.cloudUserId!==expected.cloudUserId)) throw Error('For AI notes response account or status mismatch');
  return result;
}
async function forAiDraftRequest(method, token, body) {
  const waiting=config().retryAt;
  if(waiting>Date.now()) throw Error('Blue Cloud 요청 제한 대기 중입니다.');
  const endpoint='/api/cloud-state/for_ai_draft_v1';
  const response=await fetch(new URL(endpoint,API),{
    method,
    headers:{Authorization:'Bearer '+token,'X-Cloud-App':'for-ai',...(body?{'Content-Type':'application/json'}:{})},
    body:body?JSON.stringify(body):undefined,
    signal:AbortSignal.timeout(30000)
  });
  if(response.status===429) recordRateLimit(response,endpoint);
  if(!response.ok) throw Error('For AI cloud draft HTTP '+response.status);
  clearRateLimitForEndpoint(endpoint);
  const result=await response.json();
  if(method==='GET' && result.state!==null && (!result.state || typeof result.state!=='object')) throw Error('For AI cloud draft response shape mismatch');
  if(method==='PUT' && (result.ok!==true || !Number.isInteger(result.rev))) throw Error('For AI cloud draft write response mismatch');
  return result;
}
async function forAiFeedbackHistoryRequest(token) {
  const waiting=config().retryAt;
  if(waiting>Date.now()) throw Error('Blue Cloud 요청 제한 대기 중입니다.');
  const request=route=>fetch(new URL(route,API),{
    method:'GET',
    headers:{Authorization:'Bearer '+token,'X-Cloud-App':'for-ai','Accept':'application/json'},
    signal:AbortSignal.timeout(15000)
  });
  let endpoint='/api/feedback/mine';
  let response=await request(endpoint);
  if(response.status===404) { endpoint='/api/schedule-feedback/mine'; response=await request(endpoint); }
  if(response.status===429) recordRateLimit(response,endpoint);
  if(!response.ok) throw Error('For AI feedback history HTTP '+response.status);
  clearRateLimitForEndpoint(endpoint);
  const result=await response.json();
  if(result?.ok!==true||!Array.isArray(result.items)) throw Error('For AI feedback history response shape mismatch');
  return result.items;
}
function feedbackHistoryFields(item,includeMessage=false) {
  const value={
    id:String(item?.id||''),createdAt:item?.createdAt||null,
    appId:String(item?.appId||'for_ai'),appName:String(item?.appName||''),
    kind:String(item?.kind||''),status:String(item?.status||''),scheduled:item?.scheduled===true
  };
  if(includeMessage) value.message=String(item?.message||'').slice(0,12000);
  return value;
}
async function listForAiFeedback(maxResults=20) {
  if(!Number.isInteger(maxResults)||maxResults<1||maxResults>50) throw Error('maxResults는 1~50이어야 합니다.');
  const {token,user}=await linkedCloudSession();
  const items=await forAiFeedbackHistoryRequest(token);
  return {username:user.username,count:Math.min(items.length,maxResults),items:items.slice(0,maxResults).map(item=>feedbackHistoryFields(item))};
}
async function readForAiFeedback(feedbackId) {
  if(!/^[0-9a-f-]{36}$/i.test(String(feedbackId||''))) throw Error('유효한 피드백 ID가 필요합니다.');
  const {token,user}=await linkedCloudSession();
  const items=await forAiFeedbackHistoryRequest(token);
  const item=items.find(value=>String(value?.id||'').toLowerCase()===feedbackId.toLowerCase());
  if(!item) return {username:user.username,found:false};
  return {username:user.username,found:true,item:feedbackHistoryFields(item,true)};
}
function draftSummary(state) {
  const images=Array.isArray(state?.images)?state.images:[];
  return {revision:Number(state?._rev)||0,titleLength:String(state?.title||'').length,bodyLength:String(state?.body||'').length,
    imageCount:images.length,imageBytes:images.reduce((n,image)=>n+Buffer.from(image.dataUri.slice(`data:${image.mimeType};base64,`.length),'base64').length,0),
    imageMimeTypes:images.map(image=>image?.mimeType||null)};
}
function validForAiDraftState(state) {
  return !!state && typeof state==='object' && !Array.isArray(state)
    && Number.isInteger(state._rev) && state._rev>=0
    && typeof state.title==='string' && typeof state.body==='string'
    && Array.isArray(state.images) && state.images.length<=20
    && (state.deviceId==null || (typeof state.deviceId==='string' && state.deviceId.length<=100))
    && (state.updatedAt==null || typeof state.updatedAt==='string')
    && state.images.every(image=>{
      if(!image || typeof image!=='object' || typeof image.mimeType!=='string'
        || !/^image\/[a-z0-9.+-]{1,40}$/i.test(image.mimeType) || typeof image.dataUri!=='string') return false;
      const prefix=`data:${image.mimeType};base64,`;
      if(!image.dataUri.startsWith(prefix)) return false;
      const encoded=image.dataUri.slice(prefix.length);
      return encoded.length%4===0 && /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(encoded);
    });
}
async function readForAiDraft() {
  const {token,user}=await linkedCloudSession();
  const result=await forAiDraftRequest('GET',token);
  const state=result.state;
  if(state!==null && !validForAiDraftState(state)) throw Error('For AI cloud draft state is malformed');
  return {username:user.username,draft:state===null?null:{revision:Number(state._rev)||0,title:state.title,body:state.body,...draftSummary(state)}};
}
async function writeForAiDraft(expectedRevision,title,body) {
  if(!Number.isInteger(expectedRevision)||expectedRevision<0) throw Error('expectedRevision은 0 이상의 정수여야 합니다.');
  if(typeof title!=='string'||typeof body!=='string'||title.length>1000||body.length>500000) throw Error('제목은 1000자, 본문은 500000자 이하여야 합니다.');
  const {token,user}=await linkedCloudSession();
  const fresh=(await forAiDraftRequest('GET',token)).state;
  const actualRevision=fresh===null?0:fresh?._rev;
  if(actualRevision!==expectedRevision) throw Error(`For AI draft revision changed (expected ${expectedRevision}, current ${Number.isInteger(actualRevision)?actualRevision:'invalid'}); nothing was written.`);
  if(fresh!==null && !validForAiDraftState(fresh)) throw Error('For AI cloud draft state is malformed; nothing was written.');
  const images=fresh===null?[]:fresh.images;
  const next={_rev:expectedRevision,title,body,images};
  if(fresh && Object.hasOwn(fresh,'deviceId')) next.deviceId=fresh.deviceId;
  if(fresh && fresh.title===title && fresh.body===body) {
    if(Object.hasOwn(fresh,'updatedAt')) next.updatedAt=fresh.updatedAt;
  } else next.updatedAt=new Date().toISOString();
  const encoded=JSON.stringify(next);
  if(Buffer.byteLength(encoded,'utf8')>4*1024*1024) throw Error('For AI draft exceeds the server 4 MiB limit; nothing was written.');
  const saved=await forAiDraftRequest('PUT',token,next);
  const verified=(await forAiDraftRequest('GET',token)).state;
  if(!verified || verified._rev!==saved.rev || verified.title!==title || verified.body!==body
    || JSON.stringify(verified.images)!==JSON.stringify(images) || (verified.deviceId??null)!==(next.deviceId??null)
    || (next.updatedAt!==undefined && verified.updatedAt!==next.updatedAt)) {
    throw Error('For AI draft write readback did not match; no automatic retry was made.');
  }
  return {username:user.username,verified:true,...draftSummary(verified)};
}
const NOTES_CACHE_TTL_MS=15_000;
let notesCloudCache={userId:null,fetchedAt:0,payload:null};
function invalidateNotesCache() {
  notesCloudCache={userId:null,fetchedAt:0,payload:null};
}
async function fetchCloudNotes(token,cloudUserId,{bypassCache=false}={}) {
  if(!bypassCache && notesCloudCache.userId===cloudUserId && notesCloudCache.payload
    && Date.now()-notesCloudCache.fetchedAt<NOTES_CACHE_TTL_MS) {
    return notesCloudCache.payload;
  }
  const payload=await forAiNotesRequest('GET',token);
  notesCloudCache={userId:cloudUserId,fetchedAt:Date.now(),payload};
  return payload;
}
const PROJECT_SLUG_ALIASES={
  'for-ai':'for_ai','forai':'for_ai','for ai':'for_ai','memosquare':'for_ai',
  'only-chat':'only_chat','onlychat':'only_chat','only chat':'only_chat',
  'focus-fence':'focus_fence','focusfence':'focus_fence','focus fence':'focus_fence','ff':'focus_fence',
  'errand-radar':'errand_radar','errand radar':'errand_radar',
  'everytime-reminder':'everytime_reminder','everytime reminder':'everytime_reminder','everytime':'everytime_reminder',
  'threef-browser':'threef_browser','threef browser':'threef_browser','3f':'threef_browser',
  'auto_alarm':'risesync','auto-alarm':'risesync','auto alarm':'risesync',
  'moa':'detox','isle':'detox',
  'pomodoro_desktop':'pomodoro','pomodoro-desktop':'pomodoro','auto_pomodoro':'pomodoro','vintage_pomodoro':'pomodoro',
  'selah':'selah','셀라':'selah',
  'secom':'secom','세콤':'secom',
  'aieb':'aieb',
  'plover_steno':'plover_steno','plover-steno':'plover_steno'
};
const IGNORED_PROJECT_SLUGS=new Set(['','general','other','none','null','auto','unknown']);
function normalizeProjectSlug(value) {
  const cleaned=String(value||'').trim().replace(/^[`'"[\]()]+|[`'"[\]()]+$/g,'').trim().toLocaleLowerCase();
  if(!cleaned || IGNORED_PROJECT_SLUGS.has(cleaned)) return null;
  if(Object.hasOwn(PROJECT_SLUG_ALIASES,cleaned)) return PROJECT_SLUG_ALIASES[cleaned];
  if(/^[a-z0-9][a-z0-9_-]{0,39}$/.test(cleaned)) return cleaned;
  return null;
}
function parseSlugListText(raw) {
  const text=String(raw||'').trim();
  if(!text) return [];
  const out=[];
  const backtickMatches=[...text.matchAll(/`([^`]+)`/g)];
  const tokens=backtickMatches.length>0
    ? backtickMatches.map(m=>m[1])
    : text.split(/[,/·|]+/);
  for(const tok of tokens) {
    const slug=normalizeProjectSlug(tok);
    if(slug && !out.includes(slug)) out.push(slug);
  }
  return out;
}
function extractNoteProjectMetadata(note) {
  const obj=note && typeof note==='object'?note:{};
  let primaryProject=null;
  const relatedProjects=[];
  const addRelated=slug=>{
    if(slug && slug!==primaryProject && !relatedProjects.includes(slug)) relatedProjects.push(slug);
  };
  const setOrAddPrimary=slug=>{
    if(!slug) return;
    if(!primaryProject) {
      primaryProject=slug;
      const idx=relatedProjects.indexOf(slug);
      if(idx!==-1) relatedProjects.splice(idx,1);
    } else if(slug!==primaryProject) {
      addRelated(slug);
    }
  };
  for(const key of ['project','primaryApp','primary_app','appId','app_id']) {
    const slug=normalizeProjectSlug(obj[key]);
    if(slug) { setOrAddPrimary(slug); break; }
  }
  for(const key of ['relatedProjects','related_projects','relatedApps','related_apps']) {
    const val=obj[key];
    if(Array.isArray(val)) {
      for(const item of val) addRelated(normalizeProjectSlug(item));
    } else if(typeof val==='string') {
      for(const slug of parseSlugListText(val)) addRelated(slug);
    }
  }
  const titleStr=String(obj.title||'');
  for(const m of titleStr.matchAll(/\[project:([a-z0-9_-]+)\]/gi)) {
    setOrAddPrimary(normalizeProjectSlug(m[1]));
  }
  const bodyStr=String(obj.body||'');
  let inCodeBlock=false;
  let inAutoFooter=false;
  for(const rawLine of bodyStr.split(/\r?\n/)) {
    const trimmed=rawLine.trim();
    if(trimmed.startsWith('```') || trimmed.startsWith('~~~')) {
      inCodeBlock=!inCodeBlock;
      continue;
    }
    if(inCodeBlock) continue;
    if(/^##\s*📝\s*원문/.test(trimmed)) break;
    const unboxed=trimmed.replace(/^(?:[-*]\s*\[[ xX]\]\s*)?/,'');
    if(unboxed.startsWith('─── 🤖 Auto FOR AI')) { inAutoFooter=true; continue; }
    if(inAutoFooter) {
      if(/^─{3,}/.test(unboxed)) inAutoFooter=false;
      continue;
    }
    if(!unboxed || unboxed.startsWith('[Auto FOR AI 상태]') || /^(?:상태|모델\/실행|비고|마지막\s*업데이트|처리\s*시각)\s*:/.test(unboxed)) continue;
    for(const m of trimmed.matchAll(/\[project:([a-z0-9_-]+)\]/gi)) {
      setOrAddPrimary(normalizeProjectSlug(m[1]));
    }
    if(/^\s*[-*]\s*\[[ xX]\]/.test(rawLine)) continue;
    const targetTag=/^\[대상\s*프로젝트\]\s*`?([a-z0-9_-]+|셀라|세콤)`?\s*$/i.exec(trimmed);
    if(targetTag) {
      setOrAddPrimary(normalizeProjectSlug(targetTag[1]));
      continue;
    }
    const targetApp=/^(?:[-*]\s+)?(?:\*\*)?(?:대상\s*앱|대상\s*프로젝트|대표\s*앱)(?:\*\*)?\s*:\s*(.+)$/i.exec(trimmed);
    if(targetApp) {
      const rhs=targetApp[1].trim();
      const relMatch=/\(\s*연관(?:\s*(?:앱|프로젝트))?\s*:\s*([^)]+)\)/.exec(rhs);
      const primaryPart=relMatch ? rhs.slice(0,relMatch.index).trim() : rhs;
      const bt=/`([^`]+)`/.exec(primaryPart);
      const primaryRaw=bt ? bt[1] : (primaryPart.match(/^([a-z0-9_-]+|셀라|세콤)/i)?.[1] || '');
      setOrAddPrimary(normalizeProjectSlug(primaryRaw));
      if(relMatch) {
        for(const slug of parseSlugListText(relMatch[1])) addRelated(slug);
      }
      continue;
    }
    const standaloneProject=/^(?:[-*]\s+)?(?:\*\*)?project(?:\*\*)?\s*:\s*`?([a-z0-9_-]+|셀라|세콤)`?\s*$/i.exec(trimmed);
    if(standaloneProject) {
      setOrAddPrimary(normalizeProjectSlug(standaloneProject[1]));
      continue;
    }
    const relatedLine=/^(?:[-*]\s+)?(?:\*\*)?(?:연관(?:\s*(?:앱|프로젝트))?|related[_\s-]*(?:projects?|apps?))(?:\*\*)?\s*:\s*(.+)$/i.exec(trimmed);
    if(relatedLine) {
      for(const slug of parseSlugListText(relatedLine[1])) addRelated(slug);
    }
  }
  return {primaryProject,relatedProjects};
}
function buildDeletedNoteMap(deletedIds) {
  const map=new Map();
  if(!Array.isArray(deletedIds)) return map;
  for(const entry of deletedIds) {
    if(typeof entry==='string' && entry.trim()) {
      map.set(entry.trim(),null);
    } else if(entry && typeof entry==='object' && typeof entry.id==='string' && entry.id.trim()) {
      const id=entry.id.trim();
      const ts=Date.parse(entry.deletedAt||'');
      const prev=map.get(id);
      if(map.has(id) && prev===null) continue;
      if(Number.isFinite(ts)) {
        map.set(id, prev===undefined ? ts : Math.max(prev,ts));
      } else {
        map.set(id,null);
      }
    }
  }
  return map;
}
function isNoteDeleted(note,deletedMap) {
  if(!note || typeof note!=='object') return true;
  if(note.deletedAt || note.deleted===true || note.isDeleted===true) return true;
  if(deletedMap && deletedMap.size>0 && typeof note.id==='string' && deletedMap.has(note.id)) {
    const tombTs=deletedMap.get(note.id);
    if(tombTs===null) return true;
    const updTs=Date.parse(note.updatedAt||'');
    if(!Number.isFinite(updTs) || updTs<=tombTs) return true;
  }
  return false;
}
function readLocalPlistNotes(plistPath=DEFAULT_PLIST_PATH) {
  try {
    if(!plistPath || !fs.existsSync(plistPath)) return null;
    const stat=fs.statSync(plistPath);
    if(!stat.isFile()) return null;
    const res=spawnSync('plutil',['-convert','json','-o','-',plistPath],{
      encoding:'utf8',maxBuffer:16*1024*1024,timeout:5000
    });
    if(res.status!==0 || !res.stdout) return null;
    const parsed=JSON.parse(res.stdout);
    const raw=parsed['flutter.for_ai_multi_notes_v1'] ?? parsed['flutter.bluecloud_local_notes_backup'];
    if(!raw) return null;
    const notes=typeof raw==='string'?JSON.parse(raw):raw;
    if(!Array.isArray(notes)) return null;
    const rawDeleted=parsed['flutter.for_ai_deleted_notes_v1'] ?? parsed['flutter.for_ai_deleted_tombstones_v1'];
    let deletedIds=[];
    if(rawDeleted) {
      try {
        const parsedDeleted=typeof rawDeleted==='string'?JSON.parse(rawDeleted):rawDeleted;
        if(Array.isArray(parsedDeleted)) deletedIds=parsedDeleted;
      } catch {}
    }
    const deletedMap=buildDeletedNoteMap(deletedIds);
    const activeNotes=notes.filter(n=>n && typeof n==='object' && !isNoteDeleted(n,deletedMap));
    return {source:'local',notes:activeNotes,deletedIds,mtimeMs:stat.mtimeMs};
  } catch {
    return null;
  }
}
function inferProjectForNote(title='',bodySample='') {
  const meta=extractNoteProjectMetadata({title,body:bodySample});
  if(meta.primaryProject) return hasProject(meta.primaryProject) ? meta.primaryProject : 'other';
  const t=String(title||'').toLocaleLowerCase();
  if(/\bselah\b|셀라/.test(t)) return 'selah';
  if(/detox|\bmoa\b/.test(t)) return 'detox';
  if(/focus\s*fence|\bff\b/.test(t)) return 'focus_fence';
  if(/risesync|auto[_ ]alarm/.test(t)) return 'risesync';
  if(/pomodoro|포모도로/.test(t)) return 'pomodoro';
  if(/everytime|수업\s*알리미/.test(t)) return 'everytime_reminder';
  if(/only\s*chat|onlychat/.test(t)) return 'only_chat';
  if(/\b3f\b|threef/.test(t)) return 'threef_browser';
  if(/errand|챙겨줘/.test(t)) return 'errand_radar';
  if(/secom|세콤/.test(t)) return 'secom';
  if(/for\s*ai|forai/.test(t)) return 'for_ai';
  return 'other';
}
function isBoilerplateTodoText(text='') {
  const s=String(text||'').trim();
  if(!s) return true;
  if(/^───\s*🤖\s*Auto FOR AI/u.test(s)) return true;
  if(/^\[Auto FOR AI 상태\]/u.test(s)) return true;
  if(/^상태\s*:\s*[✅⏸️❌🔄⚠️⏳📋📥]/u.test(s)) return true;
  if(/^(?:모델\/실행|비고|마지막\s*업데이트|처리\s*시각)\s*:/u.test(s)) return true;
  if(/^[─—\-=_]{3,}$/.test(s)) return true;
  return false;
}
const VALID_TODO_PROJECTS=new Set([...PROJECT_KEYS,'other']);
const VALID_TODO_TRIAGE_STATUSES=new Set(['done','blocked_external','skipped','open']);
function readTodoTriage(triageFile=TODO_TRIAGE_FILE) {
  if(triageFile===null) return {};
  try {
    const raw=fs.readFileSync(triageFile,'utf8');
    const parsed=JSON.parse(raw);
    return parsed && typeof parsed==='object' && parsed.items && typeof parsed.items==='object'?parsed.items:{};
  } catch { return {}; }
}
function writeTodoTriage(items,triageFile=TODO_TRIAGE_FILE) {
  if(!triageFile) return;
  fs.mkdirSync(path.dirname(triageFile),{recursive:true});
  fs.writeFileSync(triageFile,JSON.stringify({version:1,updatedAt:new Date().toISOString(),items},null,2));
}
function triageForAiTodos({items=[],triageFile=TODO_TRIAGE_FILE}={}) {
  if(!Array.isArray(items)||items.length===0) throw Error('items 배열이 필요합니다.');
  if(items.length>200) throw Error('한 번에 최대 200개까지 triage할 수 있습니다.');
  const store=readTodoTriage(triageFile);
  const now=new Date().toISOString();
  const updated=[];
  for(const raw of items) {
    if(!raw || typeof raw!=='object') throw Error('각 triage 항목은 객체여야 합니다.');
    const status=String(raw.status||'done');
    if(!VALID_TODO_TRIAGE_STATUSES.has(status)) throw Error('허용되지 않은 triage status입니다: '+status);
    const itemHash=raw.itemHash?String(raw.itemHash).trim():'';
    const noteId=raw.noteId?String(raw.noteId).trim():'';
    const matchText=raw.matchText?String(raw.matchText).replace(/\s+/g,' ').trim():'';
    if(!itemHash && !(noteId && matchText)) {
      throw Error('itemHash 또는 noteId+matchText가 필요합니다.');
    }
    const computedHash=itemHash || crypto.createHash('sha256').update(noteId+'\0'+matchText).digest('hex').slice(0,12);
    if(status==='open') {
      delete store[computedHash];
    } else {
      store[computedHash]={
        itemHash:computedHash,
        noteId:noteId||null,
        status,
        reason:raw.reason?String(raw.reason).slice(0,120):null,
        note:raw.note?String(raw.note).slice(0,240):null,
        pendingCloudSync:raw.pendingCloudSync===true,
        updatedAt:now
      };
    }
    updated.push({itemHash:computedHash,status});
  }
  writeTodoTriage(store,triageFile);
  return {ok:true,updatedCount:updated.length,updated};
}
function extractTodosFromNotes(notes,options={}) {
  const list=Array.isArray(notes)?notes:[];
  const project=options.project===undefined||options.project===null?null:String(options.project);
  if(project!==null && !VALID_TODO_PROJECTS.has(project)) throw Error('허용되지 않은 프로젝트입니다.');
  const noteId=options.noteId===undefined||options.noteId===null?null:String(options.noteId);
  if(noteId!==null && !/^[a-zA-Z0-9_-]{3,96}$/.test(noteId)) throw Error('유효한 For AI note ID가 필요합니다.');
  const query=options.query===undefined||options.query===null?'':String(options.query).trim().toLocaleLowerCase();
  const onlyUnchecked=options.onlyUnchecked!==false;
  const dedupe=options.dedupe!==false;
  const includeBoilerplate=options.includeBoilerplate===true;
  const includeTriaged=options.includeTriaged===true;
  const triageStore=readTodoTriage(options.triageFile===undefined?TODO_TRIAGE_FILE:options.triageFile);
  const limit=options.limit===undefined?30:options.limit;
  const offset=options.offset===undefined?0:options.offset;
  if(!Number.isInteger(limit)||limit<1||limit>100) throw Error('limit는 1~100이어야 합니다.');
  if(!Number.isInteger(offset)||offset<0) throw Error('offset는 0 이상이어야 합니다.');

  const deletedMap=buildDeletedNoteMap(options.deletedIds);
  let validNotes=0;
  let totalRawTodos=0;
  let triagedFiltered=0;
  const triagedByStatus={};
  const entries=[];
  const dedupeIndex=new Map();

  for(const note of list) {
    if(!note || typeof note!=='object' || typeof note.id!=='string') continue;
    if(isNoteDeleted(note,deletedMap)) continue;
    validNotes++;
    if(noteId && note.id!==noteId) continue;
    const noteTitle=String(note.title||'');
    const meta=extractNoteProjectMetadata(note);
    const inferredProject=meta.primaryProject
      ? (hasProject(meta.primaryProject) ? meta.primaryProject : 'other')
      : inferProjectForNote(noteTitle,'');
    const relatedProjects=meta.relatedProjects.filter(p=>p && p!==inferredProject);
    if(project && inferredProject!==project && !relatedProjects.includes(project)) continue;
    const lines=String(note.body||'').split(/\r?\n/);
    for(let idx=0;idx<lines.length;idx++) {
      const m=/^\s*[-*]\s*\[([ xX])\]\s*(.+)$/.exec(lines[idx]);
      if(!m) continue;
      const checked=m[1]!==' ';
      if(onlyUnchecked && checked) continue;
      const normalized=m[2].replace(/\s+/g,' ').trim();
      if(!normalized) continue;
      if(!includeBoilerplate && isBoilerplateTodoText(normalized)) continue;
      if(query && !normalized.toLocaleLowerCase().includes(query) && !noteTitle.toLocaleLowerCase().includes(query)) continue;

      const itemHash=crypto.createHash('sha256').update(note.id+'\0'+normalized).digest('hex').slice(0,12);
      const triageEntry=triageStore[itemHash];
      if(!includeTriaged && triageEntry && triageEntry.status && triageEntry.status!=='open') {
        triagedFiltered++;
        triagedByStatus[triageEntry.status]=(triagedByStatus[triageEntry.status]||0)+1;
        continue;
      }

      totalRawTodos++;
      const lineNumber=idx+1;
      if(dedupe) {
        const key=`${note.id}\0${checked?1:0}\0${normalized}`;
        const existing=dedupeIndex.get(key);
        if(existing) {
          existing.duplicateCount++;
          if(existing.lineNumbers.length<5) existing.lineNumbers.push(lineNumber);
          continue;
        }
        const text=normalized.length>300?normalized.slice(0,297)+'...':normalized;
        const entry={
          noteId:note.id,
          noteTitle,
          project:inferredProject,
          ...(relatedProjects.length?{relatedProjects}:{}),
          checked,
          lineNumber,
          lineNumbers:[lineNumber],
          duplicateCount:1,
          itemHash,
          ...(triageEntry?{triageStatus:triageEntry.status}:{}),
          text
        };
        dedupeIndex.set(key,entry);
        entries.push(entry);
      } else {
        const text=normalized.length>300?normalized.slice(0,297)+'...':normalized;
        entries.push({
          noteId:note.id,
          noteTitle,
          project:inferredProject,
          ...(relatedProjects.length?{relatedProjects}:{}),
          checked,
          lineNumber,
          lineNumbers:[lineNumber],
          duplicateCount:1,
          itemHash,
          ...(triageEntry?{triageStatus:triageEntry.status}:{}),
          text
        });
      }
    }
  }

  const countsByProject={};
  for(const entry of entries) {
    countsByProject[entry.project]=(countsByProject[entry.project]||0)+1;
  }
  const items=entries.slice(offset,offset+limit);
  return {
    noteCount:validNotes,
    totalRawTodos,
    uniqueTodos:entries.length,
    triagedFiltered,
    triagedByStatus,
    returnedCount:items.length,
    hasMore:offset+items.length<entries.length,
    countsByProject,
    items
  };
}
async function queryForAiTodos(options={}) {
  const source=options.source===undefined?'auto':String(options.source);
  if(!['auto','local','cloud'].includes(source)) throw Error('source는 auto, local, cloud 중 하나여야 합니다.');
  let resolvedSource=null;
  let notes=null;
  let deletedIds=options.deletedIds;
  if(source==='local' || source==='auto') {
    const local=readLocalPlistNotes(options.plistPath);
    if(local) {
      resolvedSource='local';
      notes=local.notes;
      if(deletedIds===undefined) deletedIds=local.deletedIds;
    } else if(source==='local') {
      throw Error('로컬 For AI 노트를 읽을 수 없습니다.');
    }
  }
  if(notes===null) {
    const {token,user}=await linkedCloudSession();
    const result=await fetchCloudNotes(token,user.cloudUserId);
    resolvedSource='cloud';
    notes=Array.isArray(result.notes)?result.notes:[];
    if(deletedIds===undefined) deletedIds=Array.isArray(result.deletedIds)?result.deletedIds:[];
  }
  return {source:resolvedSource,...extractTodosFromNotes(notes,{...options,deletedIds})};
}
async function toggleForAiTodo({noteId,matchText,lineNumber,checked=true,expectedRevision,dedupeAllMatches=false,completionNote='',localFallback=true,plistPath,triageFile=TODO_TRIAGE_FILE}={}) {
  if(!/^[a-zA-Z0-9_-]{3,96}$/.test(String(noteId||''))) throw Error('유효한 For AI note ID가 필요합니다.');
  if(typeof checked!=='boolean') throw Error('checked는 boolean이어야 합니다.');
  if(typeof completionNote!=='string'||completionNote.length>120||/[\r\n]/.test(completionNote)) {
    throw Error('completionNote는 줄바꿈 없는 120자 이하 문자열이어야 합니다.');
  }
  if(matchText!==undefined && (typeof matchText!=='string'||!matchText.trim()||matchText.trim().length>400)) {
    throw Error('matchText는 1~400자 문자열이어야 합니다.');
  }
  if(lineNumber!==undefined && (!Number.isInteger(lineNumber)||lineNumber<1)) {
    throw Error('lineNumber는 1 이상의 정수여야 합니다.');
  }
  if(matchText===undefined && lineNumber===undefined) {
    throw Error('matchText 또는 lineNumber 중 하나 이상이 필요합니다.');
  }
  if(expectedRevision!==undefined && (!Number.isInteger(expectedRevision)||expectedRevision<0)) {
    throw Error('expectedRevision은 0 이상의 정수여야 합니다.');
  }

  let token, user, result;
  try {
    ({token,user}=await linkedCloudSession());
    result=await fetchCloudNotes(token,user.cloudUserId,{bypassCache:true});
  } catch (cloudErr) {
    const msg=String(cloudErr?.message||'');
    const isTransient=/429|요청 제한|HTTP 5\d\d|timeout|fetch failed|ECONN|ENOTFOUND/i.test(msg);
    if(!localFallback || !isTransient) throw cloudErr;
    const local=readLocalPlistNotes(plistPath);
    const localNote=local?.notes?.find(n=>n.id===noteId);
    let resolvedText=matchText?matchText.trim().replace(/\s+/g,' '):'';
    if(localNote && typeof localNote.body==='string') {
      const lines=localNote.body.split(/\r?\n/);
      if(lineNumber!==undefined && lineNumber<=lines.length) {
        const m=/^\s*[-*]\s*\[([ xX])\]\s*(.*)$/.exec(lines[lineNumber-1]);
        if(m) resolvedText=m[2].replace(/\s+/g,' ').trim();
      } else if(matchText) {
        const needle=matchText.trim().replace(/\s+/g,' ').toLocaleLowerCase();
        for(const ln of lines) {
          const m=/^\s*[-*]\s*\[([ xX])\]\s*(.*)$/.exec(ln);
          if(m && m[2].replace(/\s+/g,' ').trim().toLocaleLowerCase().includes(needle)) {
            resolvedText=m[2].replace(/\s+/g,' ').trim();
            break;
          }
        }
      }
    }
    if(!resolvedText) throw cloudErr;
    const triaged=triageForAiTodos({
      items:[{noteId,matchText:resolvedText,status:checked?'done':'open',note:completionNote||undefined,pendingCloudSync:true}],
      triageFile
    });
    return {
      updated:true,
      mode:'local_triage',
      syncedToCloud:false,
      cloudError:msg,
      noteId,
      checked,
      toggledCount:triaged.updatedCount,
      itemHashes:triaged.updated.map(u=>u.itemHash)
    };
  }
  const currentRevision=Number(result.revision)||0;
  if(expectedRevision!==undefined && currentRevision!==expectedRevision) {
    throw Error(`For AI notes revision changed (expected ${expectedRevision}, current ${currentRevision}); nothing was written.`);
  }
  const note=(Array.isArray(result.notes)?result.notes:[]).find(n=>n.id===noteId);
  if(!note) throw Error('For AI note not found');
  if(typeof note.body!=='string') throw Error('For AI note body is malformed');

  const eol=note.body.includes('\r\n')?'\r\n':'\n';
  const lines=note.body.split(/\r?\n/);
  const checklistRegex=/^(\s*[-*]\s*)\[([ xX])\](\s*)(.*)$/;
  const needle=matchText!==undefined?matchText.trim():null;
  const normalizedNeedle=needle!==null?needle.replace(/\s+/g,' ').trim().toLocaleLowerCase():null;

  let matched=[];
  if(lineNumber!==undefined) {
    if(lineNumber>lines.length) throw Error(`lineNumber ${lineNumber}가 노트 줄 수(${lines.length})를 초과합니다.`);
    const m=checklistRegex.exec(lines[lineNumber-1]);
    if(!m) throw Error(`lineNumber ${lineNumber}는 체크리스트 항목이 아닙니다.`);
    const normalizedText=m[4].replace(/\s+/g,' ').trim();
    if(normalizedNeedle!==null && !normalizedText.toLocaleLowerCase().includes(normalizedNeedle)) {
      throw Error(`lineNumber ${lineNumber}의 내용이 matchText와 일치하지 않습니다.`);
    }
    matched=[{index:lineNumber-1,lineNumber,prefix:m[1],state:m[2],gap:m[3],text:m[4],normalized:normalizedText.toLocaleLowerCase()}];
  } else {
    const allMatches=[];
    for(let i=0;i<lines.length;i++) {
      const m=checklistRegex.exec(lines[i]);
      if(!m) continue;
      const normalizedText=m[4].replace(/\s+/g,' ').trim();
      const lower=normalizedText.toLocaleLowerCase();
      if(lower.includes(normalizedNeedle)) {
        allMatches.push({index:i,lineNumber:i+1,prefix:m[1],state:m[2],gap:m[3],text:m[4],normalized:lower});
      }
    }
    if(allMatches.length===0) throw Error('일치하는 체크리스트 항목을 찾지 못했습니다.');
    const exact=allMatches.filter(item=>item.normalized===normalizedNeedle);
    const chosen=exact.length>0?exact:allMatches;
    if(chosen.length>1) {
      const distinctTexts=new Set(chosen.map(item=>item.normalized));
      const lineList=chosen.slice(0,5).map(item=>item.lineNumber).join(', ');
      if(distinctTexts.size>1) {
        throw Error(`일치하는 항목이 여러 개입니다(줄: ${lineList}). lineNumber 또는 더 구체적인 matchText를 지정하세요.`);
      }
      if(!dedupeAllMatches) {
        throw Error(`동일한 체크리스트 항목이 ${chosen.length}개 있습니다(줄: ${lineList}). 모두 변경하려면 dedupeAllMatches=true 또는 lineNumber를 지정하세요.`);
      }
    }
    matched=chosen;
  }

  const targetMark=checked?'x':' ';
  const trimmedNote=completionNote.trim();
  const noteSuffix=trimmedNote?` (${trimmedNote})`:'';
  let changedCount=0;
  const matchedLines=[];
  for(const item of matched) {
    const wasChecked=item.state!==' ';
    let newText=item.text;
    if(checked && noteSuffix && !newText.includes(noteSuffix)) {
      newText=newText.replace(/\s+$/,'')+noteSuffix;
    }
    const nextLine=`${item.prefix}[${targetMark}]${item.gap}${newText}`;
    if(lines[item.index]!==nextLine) {
      lines[item.index]=nextLine;
      changedCount++;
    }
    matchedLines.push({lineNumber:item.lineNumber,previousChecked:wasChecked,checked});
  }

  if(changedCount===0) {
    return {updated:false,alreadyInState:true,noteId,revision:currentRevision,matchedLines};
  }

  const updatedBody=lines.join(eol);
  const now=new Date().toISOString();
  const updatedNote={...note,body:updatedBody,updatedAt:now,lastModifiedByPlatform:'mac'};
  invalidateNotesCache();
  const saved=await forAiNotesRequest('POST',token,{
    expectedRevision:currentRevision,
    notes:[updatedNote],
    deletedIds:[],
    platform:'mac',
    updatedAt:now
  });
  invalidateNotesCache();
  let persisted=(Array.isArray(saved.notes)?saved.notes:[]).find(n=>n.id===noteId);
  let verifiedRevision=saved.revision;
  if(!persisted) {
    const readback=await forAiNotesRequest('GET',token);
    persisted=(Array.isArray(readback.notes)?readback.notes:[]).find(n=>n.id===noteId);
    verifiedRevision=readback.revision;
  }
  if(!persisted || persisted.body!==updatedBody) {
    throw Error('For AI todo toggle readback did not match; no automatic retry was made.');
  }
  return {
    updated:true,
    noteId,
    previousRevision:currentRevision,
    revision:Number(verifiedRevision)||currentRevision+1,
    checked,
    toggledCount:matchedLines.length,
    matchedLines
  };
}
async function listForAiNotes(query='',maxResults=30) {
  const {token,user}=await linkedCloudSession();
  const result=await fetchCloudNotes(token,user.cloudUserId);
  const deletedMap=buildDeletedNoteMap(result.deletedIds);
  const needle=String(query||'').trim().toLocaleLowerCase();
  const matches=(Array.isArray(result.notes)?result.notes:[])
    .filter(n=>!isNoteDeleted(n,deletedMap))
    .filter(n=>!needle||String(n.title||'').toLocaleLowerCase().includes(needle)||String(n.body||'').toLocaleLowerCase().includes(needle));
  const notes=matches.slice(0,Math.max(1,Math.min(100,Number(maxResults)||30)))
    .map(n=>({id:n.id,title:n.title||'',updatedAt:n.updatedAt||null,bodyPreview:String(n.body||'').slice(0,240),attachmentCount:Array.isArray(n.attachments)?n.attachments.length:0}));
  return {username:user.username,revision:result.revision||0,matchedCount:matches.length,returnedCount:notes.length,notes};
}
async function readForAiNote(noteId) {
  if(!/^[a-zA-Z0-9_-]{3,96}$/.test(String(noteId||''))) throw Error('유효한 For AI note ID가 필요합니다.');
  const {token,user}=await linkedCloudSession();
  const result=await fetchCloudNotes(token,user.cloudUserId);
  const deletedMap=buildDeletedNoteMap(result.deletedIds);
  const note=(Array.isArray(result.notes)?result.notes:[]).find(n=>n.id===noteId && !isNoteDeleted(n,deletedMap));
  if(!note) throw Error('For AI note not found');
  const attachments=(Array.isArray(note.attachments)?note.attachments:[]).map(a=>({
    id:a.id||null,name:a.name||a.filename||null,mimeType:a.mimeType||null,
    byteLength:Number(a.byteLength)||0,blobId:a.blobId||null,
    inlineDataOmitted:typeof a.dataUri==='string'
  }));
  return {username:user.username,note:{id:note.id,title:note.title||'',body:note.body||'',createdAt:note.createdAt||null,updatedAt:note.updatedAt||null,attachments}};
}
const MAX_NOTE_ATTACHMENT_BYTES=2*1024*1024;
async function readForAiNoteAttachment(noteId,attachmentId) {
  if(!/^[a-zA-Z0-9_-]{3,96}$/.test(String(noteId||''))||!/^[a-zA-Z0-9_-]{3,96}$/.test(String(attachmentId||''))) throw Error('유효한 For AI note/attachment ID가 필요합니다.');
  const {token,user}=await linkedCloudSession();
  const result=await forAiNotesRequest('GET',token);
  const note=(Array.isArray(result.notes)?result.notes:[]).find(n=>n.id===noteId);
  if(!note) throw Error('For AI note not found');
  const attachment=(Array.isArray(note.attachments)?note.attachments:[]).find(a=>a?.id===attachmentId);
  if(!attachment||typeof attachment.blobId!=='string'||!/^blob_[A-Za-z0-9_-]{1,96}$/.test(attachment.blobId)) throw Error('For AI note attachment not found');
  const mimeType=String(attachment.mimeType||'').toLowerCase();
  if(!mimeType.startsWith('image/')) throw Error('이미지 첨부만 읽을 수 있습니다.');
  const response=await fetch(new URL('/api/for-ai/blobs/'+encodeURIComponent(attachment.blobId)+'?raw=1',API),{
    headers:{Authorization:'Bearer '+token,'X-Cloud-App':'for-ai','Accept':mimeType},
    signal:AbortSignal.timeout(15000)
  });
  if(!response.ok) throw Error('For AI attachment HTTP '+response.status);
  const announced=Number(response.headers?.get?.('content-length'))||0;
  if(announced>MAX_NOTE_ATTACHMENT_BYTES) throw Error('For AI image attachment exceeds the 2 MiB read limit.');
  const bytes=Buffer.from(await response.arrayBuffer());
  if(!bytes.length||bytes.length>MAX_NOTE_ATTACHMENT_BYTES) throw Error('For AI image attachment is empty or exceeds the 2 MiB read limit.');
  const actualMime=String(response.headers?.get?.('content-type')||'').split(';')[0].trim().toLowerCase();
  if(actualMime&&actualMime!==mimeType) throw Error('For AI attachment MIME type mismatch.');
  return {username:user.username,noteId,attachmentId,name:String(attachment.name||attachment.filename||'image').split(/[\\/]/).pop().slice(0,180),mimeType,sizeBytes:bytes.length,sha256:crypto.createHash('sha256').update(bytes).digest('hex'),dataBase64:bytes.toString('base64')};
}
function noteReadCacheFile(cloudUserId,noteId) {
  const dir=path.join(DATA,'note-read-cache');
  fs.mkdirSync(dir,{recursive:true,mode:0o700});
  const stat=fs.lstatSync(dir);
  if(!stat.isDirectory()||stat.isSymbolicLink()||stat.uid!==process.getuid()||(stat.mode&0o077)!==0) throw Error('For AI note cache directory is not private');
  const key=crypto.createHash('sha256').update(cloudUserId+'\0'+noteId).digest('hex');
  return {dir,file:path.join(dir,key+'.json')};
}
function noteDelta(oldText,newText) {
  let start=0;
  while(start<oldText.length&&start<newText.length&&oldText[start]===newText[start]) start++;
  let oldEnd=oldText.length,newEnd=newText.length;
  while(oldEnd>start&&newEnd>start&&oldText[oldEnd-1]===newText[newEnd-1]) {oldEnd--;newEnd--;}
  return {start,oldText:oldText.slice(start,oldEnd),newText:newText.slice(start,newEnd)};
}
function noteAttachmentMetadata(note) {
  return (Array.isArray(note.attachments)?note.attachments:[]).map(a=>({
    id:a.id||null,name:a.name||a.filename||null,mimeType:a.mimeType||null,
    byteLength:Number(a.byteLength)||0,blobId:a.blobId||null,inlineDataOmitted:typeof a.dataUri==='string'
  }));
}
async function readForAiNoteChanges(noteId,reset=false) {
  if(!/^[a-zA-Z0-9_-]{3,96}$/.test(String(noteId||''))) throw Error('유효한 For AI note ID가 필요합니다.');
  const {token,user}=await linkedCloudSession();
  const result=await fetchCloudNotes(token,user.cloudUserId,{bypassCache:true});
  const note=(Array.isArray(result.notes)?result.notes:[]).find(n=>n.id===noteId);
  if(!note) throw Error('For AI note not found');
  if(typeof note.title!=='string'||typeof note.body!=='string') throw Error('For AI note response shape mismatch');
  const attachments=noteAttachmentMetadata(note);
  const {dir,file}=noteReadCacheFile(user.cloudUserId,noteId);
  let previous=null;
  try {
    const stat=fs.lstatSync(file);
    if(!stat.isFile()||stat.isSymbolicLink()||stat.uid!==process.getuid()||(stat.mode&0o077)!==0) throw Error('For AI note cache file is not private');
    previous=JSON.parse(fs.readFileSync(file,'utf8'));
    if(previous.cloudUserId!==user.cloudUserId||previous.noteId!==noteId||typeof previous.title!=='string'||typeof previous.body!=='string') throw Error('For AI note cache identity mismatch');
    if(!Number.isFinite(Date.parse(previous.readAt||''))||Date.now()-Date.parse(previous.readAt)>7*24*60*60*1000) previous=null;
  } catch(e) { if(e.code!=='ENOENT') throw e; }
  const cache={cloudUserId:user.cloudUserId,noteId,title:note.title,body:note.body,attachments,updatedAt:note.updatedAt||null,readAt:new Date().toISOString()};
  const names=fs.readdirSync(dir).filter(name=>/^[a-f0-9]{64}\.json$/.test(name));
  for(const name of names) {
    if(name===path.basename(file)) continue;
    try { const stat=fs.lstatSync(path.join(dir,name)); if(!stat.isFile()||stat.isSymbolicLink()||stat.uid!==process.getuid()) continue;
      const item=JSON.parse(fs.readFileSync(path.join(dir,name),'utf8'));
      if(!Number.isFinite(Date.parse(item.readAt||''))||Date.now()-Date.parse(item.readAt)>7*24*60*60*1000) fs.unlinkSync(path.join(dir,name));
    } catch {}
  }
  const retained=fs.readdirSync(dir).filter(name=>/^[a-f0-9]{64}\.json$/.test(name)).flatMap(name=>{
    try {const cacheFile=path.join(dir,name),stat=fs.lstatSync(cacheFile);if(!stat.isFile()||stat.isSymbolicLink()||stat.uid!==process.getuid())return [];
      const item=JSON.parse(fs.readFileSync(cacheFile,'utf8'));return [{name,readAt:Date.parse(item.readAt||'')||0}];
    }catch{return [];}
  }).sort((a,b)=>b.readAt-a.readAt);
  for(const stale of retained.slice(99)) {try {const stat=fs.lstatSync(path.join(dir,stale.name));if(stat.isFile()&&!stat.isSymbolicLink()&&stat.uid===process.getuid())fs.unlinkSync(path.join(dir,stale.name));}catch{}}
  write(file,cache);
  if(reset||!previous) return {username:user.username,note:{id:note.id,title:note.title,body:note.body,createdAt:note.createdAt||null,updatedAt:note.updatedAt||null,attachments},baseline:'reset',changed:true};
  const bodyChanged=previous.body!==note.body,titleChanged=previous.title!==note.title;
  const attachmentsChanged=JSON.stringify(previous.attachments)!==JSON.stringify(attachments);
  if(!bodyChanged&&!titleChanged&&!attachmentsChanged) return {username:user.username,note:{id:note.id,updatedAt:note.updatedAt||null},baseline:'incremental',changed:false};
  return {username:user.username,note:{id:note.id,updatedAt:note.updatedAt||null},baseline:'incremental',changed:true,
    ...(titleChanged?{title:{old:previous.title,new:note.title}}:{}),...(bodyChanged?{bodyDelta:noteDelta(previous.body,note.body)}:{}),
    ...(attachmentsChanged?{attachments:{old:previous.attachments,new:attachments}}:{})};
}
async function createForAiTextNote(requestId,title,body) {
  if(!/^[a-zA-Z0-9_-]{8,96}$/.test(String(requestId||''))) throw Error('재시도해도 같은 노트가 중복 생성되지 않도록 8~96자 requestId를 지정하세요.');
  if(typeof title!=='string'||title.length>1000||typeof body!=='string'||body.length>500000) throw Error('제목은 1000자, 본문은 500000자 이하여야 합니다.');
  const noteId='codex_'+crypto.createHash('sha256').update(requestId).digest('hex').slice(0,40);
  const {token,user}=await linkedCloudSession();
  const existing=await fetchCloudNotes(token,user.cloudUserId,{bypassCache:true});
  const found=(Array.isArray(existing.notes)?existing.notes:[]).find(n=>n.id===noteId);
  if(found){
    if(found.title===title&&found.body===body) return {created:false,existing:true,noteId,revision:existing.revision||0};
    throw Error('noteId가 다른 내용의 기존 노트와 충돌합니다. 기존 노트는 변경하지 않았습니다.');
  }
  if((Array.isArray(existing.deletedIds)?existing.deletedIds:[]).some(t=>t.id===noteId)) throw Error('이 noteId는 삭제 기록에 있습니다. 다른 noteId를 지정하세요.');
  const now=new Date().toISOString();
  const note={id:noteId,title,body,imagePaths:[],attachments:[],createdAt:now,updatedAt:now,lastModifiedByPlatform:'mac'};
  const payload={notes:[note],deletedIds:[],platform:'mac',updatedAt:now};
  invalidateNotesCache();
  const saved=await forAiNotesRequest('POST',token,payload);
  invalidateNotesCache();
  const verified=await fetchCloudNotes(token,user.cloudUserId,{bypassCache:true});
  const persisted=(Array.isArray(verified.notes)?verified.notes:[]).find(n=>n.id===noteId);
  if(!persisted||persisted.title!==title||persisted.body!==body) throw Error('For AI note write readback did not match; keep this noteId for a safe retry.');
  return {created:true,noteId,revision:verified.revision||saved.revision||0,updatedAt:persisted.updatedAt};
}
function updateRow(id, changes) {
  const rows=read(JOURNAL,{});
  rows[id]=sanitizeRow({...rows[id],...changes,updatedAt:new Date().toISOString()});
  write(JOURNAL,rows);
}
const TRIAGE_DISPOSITIONS = new Set(['reviewed_no_change','needs_information','action_taken','deferred']);
function triageFeedback(feedbackId,disposition,note='') {
  if(typeof feedbackId!=='string' || !/^[0-9a-f-]{36}$/i.test(feedbackId)) throw Error('invalid_feedback_id');
  if(!TRIAGE_DISPOSITIONS.has(disposition)) throw Error('invalid_triage_disposition');
  if(typeof note!=='string' || note.length>1000) throw Error('invalid_triage_note');
  const rows=read(JOURNAL,{});
  const key=Object.keys(rows).find(id=>id.toLowerCase()===feedbackId.toLowerCase());
  const row=key?rows[key]:null;
  if(!row || row.project!=='for_ai') throw Error('for_ai_feedback_not_found');
  const terminal=['review_ready','blocked','failed','interrupted'].includes(row.status)
    || isTerminalReceiptStatus(row.receiptStatus);
  if(!terminal) throw Error('feedback_not_terminal');
  const safeNote=note.trim()
    .replace(/sk-[A-Za-z0-9_-]+/g,'[redacted-key]')
    .replace(/Bearer\s+\S+/gi,'Bearer [redacted]')
    .replace(/([?&#](?:access_token|refresh_token|id_token|auth|authorization|token|code|key|secret|signature|sig|ticket|session)=)[^&#\s<>]+/gi,'$1[redacted]')
    .slice(0,1000);
  if(row.triaged===true && row.triageDisposition===disposition && (row.triageNote||'')===safeNote) {
    return {updated:false,feedbackId:row.id||key,project:'for_ai',status:row.status,disposition,triaged:true,triagedAt:row.triagedAt||null};
  }
  const triagedAt=new Date().toISOString();
  updateRow(key,{triaged:true,triagedAt,triageDisposition:disposition,triageNote:safeNote});
  return {updated:true,feedbackId:row.id||key,project:'for_ai',status:row.status,disposition,triaged:true,triagedAt};
}
function unwrapReceipt(payload) {
  if(!payload || typeof payload!=='object') return {};
  const nested=(payload.receipt && typeof payload.receipt==='object')
    ? payload.receipt
    : (payload.data && typeof payload.data==='object')
      ? payload.data
      : (payload.item && typeof payload.item==='object')
        ? payload.item
        : null;
  return nested ? {...payload,...nested} : payload;
}
function mapReceiptStatus(receiptStatus) {
  const s=String(receiptStatus || '').toLowerCase();
  if(['queued','accepted','pending','starting','waiting','scheduled'].includes(s)) return 'queued';
  if(['completed','complete','succeeded','success','done','resolved','review_ready','finished'].includes(s)) return 'review_ready';
  if(['blocked','needs_user','needs_action','waiting_for_user'].includes(s)) return 'blocked';
  if(['failed','failure','error','rejected','dead_letter'].includes(s)) return 'failed';
  if(['cancelled','canceled','interrupted','stopped','aborted'].includes(s)) return 'interrupted';
  return 'running';
}
function isTerminalReceiptStatus(receiptStatus) {
  const mapped=mapReceiptStatus(receiptStatus);
  return mapped==='review_ready' || mapped==='blocked' || mapped==='failed' || mapped==='interrupted';
}
const SAFE_FAILURE_CATEGORIES = new Set([
  'approval_required', 'approval_denied', 'authentication', 'model_unavailable',
  'network_unavailable', 'provider_failure', 'quota_rate_limit', 'sandbox_permission_blocked'
]);
const SAFE_FAILURE_PROVIDERS = new Set([
  'account-router', 'antigravity-cli', 'codex', 'local-openai-compatible', 'ollama', 'synthetic'
]);
const SAFE_OUTCOME_CODES = new Set([
  'awaiting_execution', 'processing', 'result_available_in_only_chat_session',
  'blocked_requires_owner_review', 'failed_requires_review',
  'interrupted_not_retried_after_restart', 'waiting_for_user_reply_via_gpt_notifier',
  'status_unavailable'
]);
function safeFailureDiagnostic(value) {
  if (!value || typeof value !== 'object' || !Array.isArray(value.attempts)) return null;
  const diagnosticUnavailable=value.diagnosticUnavailable===true;
  const attempts=value.attempts.slice(-4).flatMap(attempt=>{
    if(!attempt || typeof attempt!=='object') return [];
    const safe={};
    if(SAFE_FAILURE_CATEGORIES.has(attempt.category)) safe.category=attempt.category;
    if(SAFE_FAILURE_PROVIDERS.has(attempt.provider)) safe.provider=attempt.provider;
    if(Number.isInteger(attempt.rank) && attempt.rank>=1 && attempt.rank<=100) safe.rank=attempt.rank;
    return Object.keys(safe).length?[safe]:[];
  });
  return attempts.length || diagnosticUnavailable
    ? {automaticRetry:false,manualReviewRequired:true,...(diagnosticUnavailable?{diagnosticUnavailable:true}:{}),attempts}
    : null;
}
function safeReceiptErrorCode(...values) {
  const code=values.find(value=>typeof value==='string'&&/^[a-z][a-z0-9_-]{0,63}$/i.test(value));
  return code ? code.toLowerCase() : null;
}
function resolveTerminalFailureDiagnostics({mappedStatus, failureDiagnostic: rawDiagnostic, errorCode, code, outcomeCode}) {
  const isTerminalFailure=['failed','blocked','interrupted'].includes(mappedStatus);
  const failureDiagnostic=safeFailureDiagnostic(rawDiagnostic) || (isTerminalFailure
    ? {automaticRetry:false,manualReviewRequired:true,diagnosticUnavailable:true,attempts:[]}
    : null);
  const lastAttemptCategory=Array.isArray(failureDiagnostic?.attempts) && failureDiagnostic.attempts.length>0
    ? failureDiagnostic.attempts[failureDiagnostic.attempts.length-1]?.category
    : null;
  const fallbackErrorCode=isTerminalFailure
    ? (SAFE_OUTCOME_CODES.has(outcomeCode)
      ? outcomeCode
      : mappedStatus==='failed'
        ? 'failed_requires_review'
        : mappedStatus==='blocked'
          ? 'blocked_requires_owner_review'
          : 'interrupted_not_retried_after_restart')
    : null;
  return {
    failureDiagnostic,
    errorCode:safeReceiptErrorCode(errorCode,code,lastAttemptCategory,fallbackErrorCode)
  };
}
function formatReceiptSummary({project, taskId, receiptStatus, duplicate, errorCode, failureDiagnostic: rawDiagnostic}) {
  const failureDiagnostic=safeFailureDiagnostic(rawDiagnostic);
  const mapped=mapReceiptStatus(receiptStatus);
  const head=mapped==='review_ready'
    ? 'Only Chat 처리 완료'
    : mapped==='queued'
      ? 'Only Chat 대기열 접수'
    : mapped==='running'
      ? 'Only Chat 작업 진행 중'
    : mapped==='blocked'
      ? 'Only Chat 작업 차단'
    : mapped==='failed'
      ? 'Only Chat 처리 실패'
      : mapped==='interrupted'
        ? 'Only Chat 작업 중단'
        : duplicate
          ? 'Only Chat 중복 영수증 확인'
          : 'Only Chat 접수 완료';
  const parts=[head, `project=${project}`];
  if(taskId) parts.push(`task=${taskId}`);
  if(receiptStatus) parts.push(`status=${receiptStatus}`);
  if(errorCode) parts.push(`code=${errorCode}`);
  if(failureDiagnostic) {
    const attempts=failureDiagnostic.attempts.map(attempt=>[attempt.provider,attempt.rank?`rank${attempt.rank}`:null,attempt.category].filter(Boolean).join(':')).join(',');
    if(attempts) parts.push(`원인=${attempts}`);
    if(failureDiagnostic.diagnosticUnavailable) parts.push('안전한 실패 진단이 상태 API에서 누락됨');
    parts.push(failureDiagnostic.automaticRetry?'자동 재시도 가능':'자동 재시도 안 함');
  }
  return parts.join(' · ');
}
function parseOnlyChatReceipt(httpStatus, payload) {
  if(!payload || typeof payload!=='object') throw Error('Only Chat 응답 형식 오류');
  const r=unwrapReceipt(payload);
  const duplicate=Boolean(r.duplicate===true || r.alreadyAccepted===true || r.deduplicated===true || r.code==='DUPLICATE' || r.status==='duplicate');
  const hasQueueReceipt=typeof r.taskId==='string' && !!r.taskId
    && PROJECT_KEYS.includes(r.project)
    && typeof r.status==='string' && !!r.status;
  const accepted=(httpStatus>=200 && httpStatus<300 && payload.ok===true && (r.accepted===true || duplicate || hasQueueReceipt))
    || (httpStatus===409 && duplicate && hasQueueReceipt);
  if(!accepted) throw Error('Only Chat 수신 거절');
  const rawStatus=r.status==='duplicate'
    ? (r.taskStatus || r.receiptStatus || 'accepted')
    : (r.status || r.taskStatus || r.receiptStatus || 'accepted');
  const receiptStatus=typeof rawStatus==='string' && rawStatus ? rawStatus : 'accepted';
  const resolved=resolveTerminalFailureDiagnostics({
    mappedStatus:mapReceiptStatus(receiptStatus),
    failureDiagnostic:r.failureDiagnostic,
    errorCode:r.errorCode,
    code:r.code,
    outcomeCode:r.outcomeCode
  });
  return {
    accepted:true,
    duplicate,
    taskId:typeof r.taskId==='string' && r.taskId ? r.taskId : null,
    receiptStatus,
    ...(resolved.errorCode?{errorCode:resolved.errorCode}:{}),
    ...(resolved.failureDiagnostic?{failureDiagnostic:resolved.failureDiagnostic}:{})
  };
}
function onlyChatEndpoint(pathname) {
  return ONLY_CHAT_API.replace(/\/$/,'') + pathname;
}
function readLatestJsonCandidate(candidates) {
  let best = null;
  let bestTs = -1;
  for(const p of candidates) {
    try {
      if(!fs.existsSync(p)) continue;
      const raw = JSON.parse(fs.readFileSync(p,'utf8'));
      if(raw && typeof raw === 'object') {
        const ts = Number(raw.updatedAtMs || 0);
        if(!best || ts >= bestTs) { best = raw; bestTs = ts; }
      }
    } catch {}
  }
  return best;
}
function isAutoForAiPaused() {
  const configCandidates = process.env.FOR_AI_AUTO_CONFIG_FILE
    ? [process.env.FOR_AI_AUTO_CONFIG_FILE]
    : [
        path.join(os.homedir(),'Library','Containers','com.rogan.memosquare','Data','Library','Application Support','com.rogan.memosquare','auto_for_ai_config.json'),
        path.join(os.homedir(),'Library','Application Support','For_AI','auto_for_ai_config.json')
      ];
  const cfg = readLatestJsonCandidate(configCandidates);
  if ((cfg?.executionMode || 'agent') !== 'onlychat') return true;

  const stateCandidates = process.env.FOR_AI_AUTO_STATE_FILE
    ? [process.env.FOR_AI_AUTO_STATE_FILE]
    : [
        path.join(os.homedir(),'Library','Containers','com.rogan.memosquare','Data','Library','Application Support','com.rogan.memosquare','auto_for_ai_state.json'),
        path.join(os.homedir(),'Library','Application Support','For_AI','auto_for_ai_state.json')
      ];
  const best = readLatestJsonCandidate(stateCandidates);
  return best?.onlychatPaused !== false;
}
async function isOnlyChatRunning() {
  try {
    const controller = new AbortController();
    const t = setTimeout(()=>controller.abort(), 2000);
    const res = await fetch(onlyChatEndpoint('/api/forai-feedback/status'), { signal: controller.signal });
    clearTimeout(t);
    return res && res.status >= 200 && res.status < 500;
  } catch {
    return false;
  }
}
function toNumberOrNull(v) {
  if(typeof v==='number' && Number.isFinite(v)) return v;
  if(typeof v==='string' && v.trim()) {
    const n=Number(v.trim());
    return Number.isFinite(n) ? n : null;
  }
  return null;
}
function isValidAccountChainPayload(decoded) {
  if(!decoded || typeof decoded!=='object' || Array.isArray(decoded)) return false;
  if(Array.isArray(decoded.accounts) || Array.isArray(decoded.chain)) return true;
  if(decoded.accountRouter && typeof decoded.accountRouter==='object' && Array.isArray(decoded.accountRouter.accounts)) return true;
  return false;
}
async function fetchAccountChainPayload({routerEndpoint, onlyChatToken} = {}) {
  const candidates=[];
  for(const raw of [routerEndpoint, process.env.FOR_AI_AIEB_API, AIEB_API, ONLY_CHAT_API]) {
    if(typeof raw!=='string') continue;
    const clean=raw.trim().replace(/\/+$/,'');
    if(clean && !candidates.includes(clean)) candidates.push(clean);
  }
  const headers={};
  if(typeof onlyChatToken==='string' && onlyChatToken.trim()) {
    headers.Authorization='Bearer '+onlyChatToken.trim();
  }
  for(const baseUrl of candidates) {
    try {
      const res=await fetch(baseUrl+'/api/v1/account-chain',{
        method:'GET',
        headers,
        signal:AbortSignal.timeout(2000)
      });
      if(res && res.ok) {
        const decoded=await res.json();
        if(isValidAccountChainPayload(decoded)) return decoded;
      }
    } catch {}
  }
  try {
    const res=await fetch(onlyChatEndpoint('/api/status'),{
      method:'GET',
      headers,
      signal:AbortSignal.timeout(2000)
    });
    if(res && res.ok) {
      const decoded=await res.json();
      if(decoded?.accountRouter && typeof decoded.accountRouter==='object' && Array.isArray(decoded.accountRouter.accounts)) {
        return decoded.accountRouter;
      }
    }
  } catch {}
  return null;
}
function normalizeAvailability(rawAcc, nowMs) {
  if(rawAcc.enabled===false) return {eligible:false,reason:'disabled',availability:'disabled'};
  const rawAvail=String(rawAcc.availability ?? rawAcc.status ?? '').trim().toLowerCase();
  if(rawAcc.authenticated===false || rawAvail==='authentication_required' || rawAvail==='auth_required' || rawAvail==='unauthenticated' || rawAvail==='token_expired' || rawAvail==='login_required') {
    return {eligible:false,reason:'authentication_required',availability:'authentication_required'};
  }
  const cooldownMs=toNumberOrNull(rawAcc.cooldownUntilMs) ?? (rawAcc.cooldownUntil ? Date.parse(String(rawAcc.cooldownUntil)) : null);
  if(cooldownMs!==null && Number.isFinite(cooldownMs) && cooldownMs>nowMs) {
    return {eligible:false,reason:'cooldown',availability:'cooldown'};
  }
  if(rawAcc.quotaThrottled===true || rawAvail==='quota_limited' || rawAvail==='quota_exhausted' || rawAvail==='rate_limited') {
    return {eligible:false,reason:'quota_limited',availability:'quota_limited'};
  }
  const remaining=toNumberOrNull(rawAcc.remainingPercent ?? rawAcc.quotaPercent);
  return {eligible:true,reason:'available',availability:rawAvail || 'available',remainingPercent:remaining};
}
function extractAccountModels(rawAcc) {
  const out=[];
  for(const k of ['model','defaultModel','selectedModel']) {
    if(typeof rawAcc[k]==='string' && rawAcc[k].trim()) out.push(rawAcc[k].trim());
  }
  if(Array.isArray(rawAcc.models)) {
    for(const m of rawAcc.models) {
      if(typeof m==='string' && m.trim()) out.push(m.trim());
      else if(m && typeof m==='object') {
        const id=String(m.id ?? m.model ?? m.name ?? '').trim();
        if(id) out.push(id);
      }
    }
  }
  return out;
}
function accountMatchesModel(rawAcc, modelName) {
  const target=String(modelName || '').trim().toLowerCase();
  if(!target) return false;
  return extractAccountModels(rawAcc).some(m=>m.toLowerCase()===target);
}
function pickAccountModel(rawAcc, preferredModel) {
  const models=extractAccountModels(rawAcc);
  if(preferredModel) {
    const match=models.find(m=>m.toLowerCase()===preferredModel.toLowerCase());
    if(match) return match;
  }
  return models[0] || null;
}
function resolveAccountChainModel(chainPayload, opts = {}) {
  const rawPreferred=typeof opts.preferredModel==='string' ? opts.preferredModel.trim() : '';
  const normalizedPreferred=(!rawPreferred || rawPreferred===AUTOMATIC_ROUTER_MODEL) ? null : rawPreferred;
  if(!chainPayload || typeof chainPayload!=='object') {
    return {hasChainData:false,selectedModel:normalizedPreferred,preferredModel:normalizedPreferred,reason:'no_account_chain_data'};
  }
  let root=null;
  if(Array.isArray(chainPayload.accounts)) root=chainPayload;
  else if(chainPayload.accountRouter && Array.isArray(chainPayload.accountRouter.accounts)) root=chainPayload.accountRouter;
  else if(Array.isArray(chainPayload.chain)) root={...chainPayload,accounts:chainPayload.chain};
  if(!root) {
    return {hasChainData:false,selectedModel:normalizedPreferred,preferredModel:normalizedPreferred,reason:'no_account_chain_accounts'};
  }
  const rawAccounts=root.accounts.filter(a=>a && typeof a==='object' && !Array.isArray(a));
  const revision=toNumberOrNull(root.revision);
  if(rawAccounts.length===0) {
    return {hasChainData:false,selectedModel:normalizedPreferred,preferredModel:normalizedPreferred,revision,reason:'empty_account_chain'};
  }
  const thresholdPercent=toNumberOrNull(root.thresholdPercent ?? root.threshold);
  const nowMs=typeof opts.nowMs==='number' ? opts.nowMs : Date.now();
  const allowFallback=opts.allowFallback!==false;
  const autoRecover=opts.autoRecover!==false;
  const previousResolution=opts.previousResolution && typeof opts.previousResolution==='object' ? opts.previousResolution : null;
  const excludedIds=opts.excludedAccountIds instanceof Set ? opts.excludedAccountIds : new Set(Array.isArray(opts.excludedAccountIds) ? opts.excludedAccountIds : []);
  const excludedReason=String(opts.excludedReason || 'quota_limited');
  const priorityIndexById=new Map();
  if(Array.isArray(opts.accountPriorityOrder)) {
    for(const rawId of opts.accountPriorityOrder) {
      const id=String(rawId || '').trim();
      if(id && !priorityIndexById.has(id)) priorityIndexById.set(id, priorityIndexById.size);
    }
  }
  const indexed=rawAccounts.map((acc,idx)=>({acc,idx})).sort((a,b)=>{
    if(priorityIndexById.size>0) {
      const idA=String(a.acc.id || '').trim();
      const idB=String(b.acc.id || '').trim();
      const pA=priorityIndexById.has(idA) ? priorityIndexById.get(idA) : null;
      const pB=priorityIndexById.has(idB) ? priorityIndexById.get(idB) : null;
      if(pA!==null && pB!==null && pA!==pB) return pA-pB;
      if(pA!==null && pB===null) return -1;
      if(pA===null && pB!==null) return 1;
    }
    const rA=toNumberOrNull(a.acc.rank ?? a.acc.priority) ?? (a.idx+1);
    const rB=toNumberOrNull(b.acc.rank ?? b.acc.priority) ?? (b.idx+1);
    if(rA!==rB) return rA-rB;
    return a.idx-b.idx;
  });
  const evaluated=indexed.map(({acc,idx})=>{
    const id=String(acc.id || '').trim();
    const overridePrio=priorityIndexById.has(id) ? priorityIndexById.get(id) : null;
    const rank=overridePrio!==null ? (overridePrio+1) : (toNumberOrNull(acc.rank ?? acc.priority) ?? (idx+1));
    let ev;
    if(id && excludedIds.has(id)) {
      ev={eligible:false,reason:excludedReason,availability:excludedReason,remainingPercent:toNumberOrNull(acc.remainingPercent ?? acc.quotaPercent)};
    } else {
      ev=normalizeAvailability(acc, nowMs);
      if(ev.eligible && ev.remainingPercent!==null) {
        if((thresholdPercent!==null && ev.remainingPercent<=thresholdPercent) || ev.remainingPercent<=0) {
          ev={eligible:false,reason:'quota_below_threshold',availability:'quota_limited',remainingPercent:ev.remainingPercent};
        }
      } else if(ev.eligible && ev.availability!=='available' && ev.availability!=='ready' && ev.availability!=='ok' && ev.availability!=='healthy') {
        ev={eligible:false,reason:ev.availability,availability:ev.availability,remainingPercent:ev.remainingPercent};
      }
    }
    return {acc,rank,id,ev};
  });
  const makeSkipped=(item)=>({accountId:item.id,rank:item.rank,model:pickAccountModel(item.acc),reason:item.ev.reason});
  if(!autoRecover && previousResolution?.isFallback && (!normalizedPreferred || String(previousResolution.preferredModel || '').toLowerCase()===normalizedPreferred.toLowerCase())) {
    const prevId=String(previousResolution.accountId || '').trim();
    const prevModel=String(previousResolution.selectedModel || '').trim();
    for(const item of evaluated) {
      if(!item.ev.eligible) continue;
      const matched=prevId ? item.id===prevId : (prevModel && accountMatchesModel(item.acc, prevModel));
      if(!matched) continue;
      const modelId=prevModel ? (pickAccountModel(item.acc, prevModel) || pickAccountModel(item.acc)) : pickAccountModel(item.acc);
      if(!modelId) continue;
      return {
        hasChainData:true,selectedModel:modelId,provider:String(item.acc.provider || 'account-router'),
        accountId:item.id || null,selectedRank:item.rank,preferredModel:normalizedPreferred,
        isFallback:true,recovered:false,allUnavailable:false,reason:'fallback_sticky_auto_recover_disabled',
        revision,skippedAccounts:Array.isArray(previousResolution.skippedAccounts) ? previousResolution.skippedAccounts : []
      };
    }
  }
  const skippedAll=[];
  if(normalizedPreferred) {
    const skippedForPreferred=[];
    for(const item of evaluated) {
      if(!accountMatchesModel(item.acc, normalizedPreferred)) continue;
      if(item.ev.eligible) {
        const modelId=pickAccountModel(item.acc, normalizedPreferred);
        const isFallback=skippedForPreferred.length>0;
        const recovered=!isFallback && Boolean(previousResolution?.isFallback || previousResolution?.allUnavailable);
        return {
          hasChainData:true,selectedModel:modelId,provider:String(item.acc.provider || 'account-router'),
          accountId:item.id || null,selectedRank:item.rank,preferredModel:normalizedPreferred,
          isFallback,recovered,allUnavailable:false,
          reason:isFallback ? 'fallback_after_'+skippedForPreferred[0].reason : (recovered ? 'recovered_to_primary_rank' : 'preferred_model_available'),
          revision,skippedAccounts:skippedForPreferred
        };
      }
      skippedForPreferred.push(makeSkipped(item));
    }
    if(allowFallback) {
      for(const item of evaluated) {
        if(!item.ev.eligible) { skippedAll.push(makeSkipped(item)); continue; }
        const modelId=pickAccountModel(item.acc);
        if(!modelId) continue;
        const firstReason=(skippedForPreferred[0] || skippedAll[0])?.reason || 'unavailable';
        return {
          hasChainData:true,selectedModel:modelId,provider:String(item.acc.provider || 'account-router'),
          accountId:item.id || null,selectedRank:item.rank,preferredModel:normalizedPreferred,
          isFallback:true,recovered:false,allUnavailable:false,reason:'fallback_after_'+firstReason,
          revision,skippedAccounts:skippedForPreferred.length ? skippedForPreferred : skippedAll
        };
      }
    } else if(skippedForPreferred.length>0) {
      return {
        hasChainData:true,selectedModel:normalizedPreferred,preferredModel:normalizedPreferred,
        isFallback:false,recovered:false,allUnavailable:true,
        reason:'fallback_disabled_'+skippedForPreferred[0].reason,
        revision,skippedAccounts:skippedForPreferred
      };
    }
    const allSkipped=skippedForPreferred.length ? skippedForPreferred : evaluated.filter(e=>!e.ev.eligible).map(makeSkipped);
    return {
      hasChainData:true,selectedModel:normalizedPreferred,preferredModel:normalizedPreferred,
      isFallback:false,recovered:false,allUnavailable:true,reason:'all_accounts_unavailable',
      revision,skippedAccounts:allSkipped
    };
  }
  for(const item of evaluated) {
    if(!item.ev.eligible) {
      if(!allowFallback && item.rank===1) {
        return {
          hasChainData:true,selectedModel:pickAccountModel(item.acc),preferredModel:null,
          isFallback:false,recovered:false,allUnavailable:true,
          reason:'fallback_disabled_'+item.ev.reason,revision,skippedAccounts:[makeSkipped(item)]
        };
      }
      skippedAll.push(makeSkipped(item));
      continue;
    }
    const modelId=pickAccountModel(item.acc);
    if(!modelId) continue;
    const isFallback=skippedAll.length>0;
    const recovered=!isFallback && Boolean(previousResolution?.isFallback || previousResolution?.allUnavailable);
    return {
      hasChainData:true,selectedModel:modelId,provider:String(item.acc.provider || 'account-router'),
      accountId:item.id || null,selectedRank:item.rank,preferredModel:null,
      isFallback,recovered,allUnavailable:false,
      reason:isFallback ? 'fallback_after_'+skippedAll[0].reason : (recovered ? 'recovered_to_primary_rank' : 'primary_rank_available'),
      revision,skippedAccounts:skippedAll
    };
  }
  return {
    hasChainData:true,selectedModel:null,preferredModel:null,
    isFallback:false,recovered:false,allUnavailable:true,reason:'all_accounts_unavailable',
    revision,skippedAccounts:skippedAll
  };
}
function loadAccountChainResolution(scopeKey) {
  const all=read(ACCOUNT_CHAIN_RESOLUTIONS_FILE,{});
  const entry=all && typeof all==='object' ? all[scopeKey] : null;
  return entry && typeof entry==='object' && entry.hasChainData ? entry : null;
}
function saveAccountChainResolution(scopeKey, resolution) {
  if(!resolution || !resolution.hasChainData) return;
  const all=read(ACCOUNT_CHAIN_RESOLUTIONS_FILE,{});
  write(ACCOUNT_CHAIN_RESOLUTIONS_FILE,{...(all && typeof all==='object' ? all : {}),[scopeKey]:resolution});
}
function classifyOnlyChatDispatchFailure(statusCode, payload) {
  const code=String(payload?.errorCode || payload?.code || '').trim().toLowerCase();
  const err=String(payload?.error || '').trim().toLowerCase();
  if(code==='quota_limited' || code==='quota_exhausted' || code==='rate_limited' || statusCode===429) return 'quota_limited';
  if(code==='authentication_required' || code==='auth_required' || code==='token_expired' || statusCode===401 || statusCode===403) return 'authentication_required';
  if(code==='provider_failure' || statusCode===502 || statusCode===503 || err.includes('quota') || err.includes('auth')) return 'provider_failure';
  return null;
}
async function postOnlyChatFeedback(item, project, c) {
  if(!c?.token) throw Error('Only Chat 인증 토큰이 없습니다.');
  if(!/^[0-9a-f-]{36}$/i.test(item?.id || '')) throw Error('유효하지 않은 피드백 ID입니다.');
  if(!PROJECT_KEYS.includes(project)) throw Error('허용되지 않은 프로젝트입니다.');
  const taskRouting=(item?.taskRouting && typeof item.taskRouting==='object' && !Array.isArray(item.taskRouting))
    ? {...item.taskRouting}
    : null;
  const rawOrder=Array.isArray(item?.accountPriorityOrder) && item.accountPriorityOrder.length>0
    ? item.accountPriorityOrder
    : (Array.isArray(taskRouting?.accountPriorityOrder) ? taskRouting.accountPriorityOrder : []);
  const accountPriorityOrder=rawOrder.filter(v=>typeof v==='string' && v.trim()).map(v=>v.trim());
  const allowFallback=typeof taskRouting?.enableAccountFallback==='boolean' ? taskRouting.enableAccountFallback : true;
  const autoRecover=typeof taskRouting?.autoRecoverPrimaryAccount==='boolean' ? taskRouting.autoRecoverPrimaryAccount : true;
  let preferredModel=null;
  if(taskRouting?.selectedModelLabel!==AUTOMATIC_ROUTER_MODEL) {
    const candidateModel=String(
      taskRouting?.configuredAccountRouterModelSelection ||
      taskRouting?.accountRouterModelSelection ||
      item?.accountRouterModelSelection ||
      ''
    ).trim();
    if(candidateModel && candidateModel!==AUTOMATIC_ROUTER_MODEL) preferredModel=candidateModel;
  }
  const scopeKey=String(item?.appId || project || 'for_ai').trim() || 'for_ai';
  let chainResolution=null;
  const isPloverAuto=item?.appId==='plover_steno' && !preferredModel;
  if(!isPloverAuto) {
    const chainPayload=await fetchAccountChainPayload({onlyChatToken:c.token});
    if(chainPayload) {
      const prev=loadAccountChainResolution(scopeKey);
      chainResolution=resolveAccountChainModel(chainPayload,{
        preferredModel,
        previousResolution:prev,
        accountPriorityOrder,
        allowFallback,
        autoRecover
      });
      if(chainResolution.hasChainData) {
        saveAccountChainResolution(scopeKey, chainResolution);
      }
    }
  }
  const buildBody=(resolution)=>{
    const bodyPayload={
      feedbackId:item.id,
      project,
      message:(OWNER_APP_IDS.includes(item.appId)?'[앱 피드백 · '+(item.appName||item.appId)+' · '+(item.platform||'?')+(item.appVersion?' v'+item.appVersion:'')+']\n':'')+String(item.message || '')
    };
    let effectiveModel=typeof item?.accountRouterModelSelection==='string' && item.accountRouterModelSelection.trim()
      ? item.accountRouterModelSelection.trim()
      : null;
    if(resolution?.hasChainData && !resolution.allUnavailable && resolution.selectedModel) {
      effectiveModel=resolution.selectedModel;
    }
    if(effectiveModel) bodyPayload.accountRouterModelSelection=effectiveModel;
    const effectiveAccountId=(resolution?.hasChainData && typeof resolution.accountId==='string' && resolution.accountId.trim())
      ? resolution.accountId.trim()
      : (typeof item?.selectedAccountId==='string' && item.selectedAccountId.trim() ? item.selectedAccountId.trim() : null);
    if(effectiveAccountId) bodyPayload.selectedAccountId=effectiveAccountId;
    if(item?.routingProfile && typeof item.routingProfile==='object' && !Array.isArray(item.routingProfile)) {
      bodyPayload.routingProfile=item.routingProfile;
    } else if(item?.appId==='plover_steno') {
      bodyPayload.routingProfile={
        schemaVersion:1,
        profileId:'plover_steno_tutor_low_cost',
        appId:'plover_steno',
        onlyChatPort:8899,
        onlyChatEndpoint:'http://127.0.0.1:8899',
        routerTarget:'aieb',
        costTier:'low_cost',
        taskScope:'steno_tutor_qa',
        preferredModels:['qwen2.5:3b','gemini-4-hydrogen-low','gemini-4-neon-low','gemini-4-carbon-low','gpt-5.6-luna']
      };
      if(!bodyPayload.accountRouterModelSelection) bodyPayload.accountRouterModelSelection='qwen2.5:3b';
    }
    if(resolution?.hasChainData) {
      bodyPayload.selectedRoute=resolution;
    } else if(item?.selectedRoute && typeof item.selectedRoute==='object' && !Array.isArray(item.selectedRoute)) {
      bodyPayload.selectedRoute=item.selectedRoute;
    }
    if(taskRouting) {
      const nextTaskRouting={...taskRouting};
      if(preferredModel) nextTaskRouting.configuredAccountRouterModelSelection=preferredModel;
      if(effectiveModel) nextTaskRouting.accountRouterModelSelection=effectiveModel;
      if(effectiveAccountId) nextTaskRouting.selectedAccountId=effectiveAccountId;
      if(resolution?.hasChainData) nextTaskRouting.selectedRoute=resolution;
      if(accountPriorityOrder.length>0) nextTaskRouting.accountPriorityOrder=accountPriorityOrder;
      nextTaskRouting.enableAccountFallback=allowFallback;
      nextTaskRouting.autoRecoverPrimaryAccount=autoRecover;
      bodyPayload.taskRouting=nextTaskRouting;
    }
    if(accountPriorityOrder.length>0) {
      bodyPayload.accountPriorityOrder=accountPriorityOrder;
    }
    return bodyPayload;
  };
  const sendPost=async(bodyPayload)=>{
    let response;
    try {
      response=await fetch(onlyChatEndpoint('/api/integrations/for-ai/feedback'),{
        method:'POST',
        headers:{'Authorization':'Bearer '+c.token,'Content-Type':'application/json'},
        body:JSON.stringify(bodyPayload),
        signal:AbortSignal.timeout(15000)
      });
    } catch {
      throw Error('Only Chat 연결 실패');
    }
    let payload=null;
    try { payload=await response.json(); } catch {}
    return {response,payload};
  };
  let {response,payload}=await sendPost(buildBody(chainResolution));
  if(!response.ok && response.status!==409 && allowFallback && chainResolution?.hasChainData && chainResolution.accountId) {
    const failureKind=classifyOnlyChatDispatchFailure(response.status, payload);
    if(failureKind) {
      const freshPayload=await fetchAccountChainPayload({onlyChatToken:c.token});
      if(freshPayload) {
        const retryResolution=resolveAccountChainModel(freshPayload,{
          preferredModel,
          previousResolution:chainResolution,
          accountPriorityOrder,
          excludedAccountIds:new Set([chainResolution.accountId]),
          excludedReason:failureKind,
          allowFallback,
          autoRecover
        });
        if(retryResolution.hasChainData && !retryResolution.allUnavailable && retryResolution.selectedModel) {
          saveAccountChainResolution(scopeKey, retryResolution);
          ({response,payload}=await sendPost(buildBody(retryResolution)));
        }
      }
    }
  }
  if(!response.ok) {
    if(response.status===409 && payload) return parseOnlyChatReceipt(409, payload);
    throw Error('Only Chat HTTP '+response.status);
  }
  return parseOnlyChatReceipt(response.status, payload);
}
async function getOnlyChatFeedbackStatus(feedbackId, c) {
  if(!c?.token) throw Error('Only Chat 인증 토큰이 없습니다.');
  if(!/^[0-9a-f-]{36}$/i.test(feedbackId || '')) throw Error('유효하지 않은 피드백 ID입니다.');
  let response;
  try {
    response=await fetch(onlyChatEndpoint('/api/integrations/for-ai/feedback/'+encodeURIComponent(feedbackId)),{
      method:'GET',
      headers:{'Authorization':'Bearer '+c.token,'Accept':'application/json'},
      signal:AbortSignal.timeout(15000)
    });
  } catch {
    throw Error('Only Chat 상태 조회 연결 실패');
  }
  if(!response.ok) throw Error('Only Chat HTTP '+response.status);
  let payload;
  try { payload=await response.json(); } catch { throw Error('Only Chat 응답 형식 오류'); }
  if(!payload || typeof payload!=='object' || payload.ok===false) throw Error('Only Chat 상태 조회 거절');
  const r=unwrapReceipt(payload);
  if(r.feedbackId && String(r.feedbackId).toLowerCase()!==String(feedbackId).toLowerCase()) throw Error('Only Chat 영수증 ID 불일치');
  const rawStatus=r.status || r.taskStatus || r.receiptStatus || null;
  if(typeof rawStatus!=='string' || !rawStatus) throw Error('Only Chat 상태 정보 없음');
  const mappedStatus=mapReceiptStatus(rawStatus);
  const {failureDiagnostic, errorCode}=resolveTerminalFailureDiagnostics({
    mappedStatus,
    failureDiagnostic:r.failureDiagnostic,
    errorCode:r.errorCode,
    code:r.code,
    outcomeCode:r.outcomeCode
  });
  const statusResult={
    feedbackId,
    taskId:typeof r.taskId==='string' && r.taskId ? r.taskId : null,
    receiptStatus:rawStatus,
    project:(PROJECT_KEYS.includes(r.project)) ? r.project : null,
    errorCode,
    ...(SAFE_OUTCOME_CODES.has(r.outcomeCode)?{outcomeCode:r.outcomeCode}:{}),
    ...(typeof r.analysisOnly==='boolean'?{analysisOnly:r.analysisOnly}:{}),
    ...(typeof r.implementationCompleted==='boolean'?{implementationCompleted:r.implementationCompleted}:{}),
    ...(typeof r.updatedAt==='string'&&Number.isFinite(Date.parse(r.updatedAt))?{updatedAt:r.updatedAt}:{}),
    ...(failureDiagnostic?{failureDiagnostic}:{})
  };
  syncLocalReceiptFromStatus(feedbackId,statusResult,{requireExisting:true});
  return statusResult;
}
function syncLocalReceiptFromStatus(feedbackId, meta, {requireExisting=true}={}) {
  const rows=read(JOURNAL,{});
  const key=Object.keys(rows).find(k=>k.toLowerCase()===String(feedbackId || '').toLowerCase()) || feedbackId;
  const row=rows[key];
  if(requireExisting && !row) return null;
  const nextReceiptStatus=meta.receiptStatus || row?.receiptStatus || 'accepted';
  const nextLocalStatus=mapReceiptStatus(nextReceiptStatus);
  const nextTaskId=meta.taskId || row?.taskId || null;
  const nextProject=meta.project || row?.project || 'for_ai';
  const resolved=resolveTerminalFailureDiagnostics({
    mappedStatus:nextLocalStatus,
    failureDiagnostic:meta.failureDiagnostic || row?.failureDiagnostic,
    errorCode:meta.errorCode || row?.remoteErrorCode || row?.errorCode,
    outcomeCode:meta.outcomeCode || row?.outcomeCode
  });
  updateRow(key,{
    project:nextProject,
    taskId:nextTaskId,
    status:nextLocalStatus,
    receiptStatus:nextReceiptStatus,
    lastPolledAt:new Date().toISOString(),
    ...(isTerminalReceiptStatus(nextReceiptStatus)?{completedAt:row?.completedAt || new Date().toISOString()}:{}),
    ...(resolved.errorCode?{remoteErrorCode:resolved.errorCode}:{}),
    ...(resolved.failureDiagnostic?{failureDiagnostic:resolved.failureDiagnostic}:{}),
    lastPollError:null,
    result:formatReceiptSummary({
      project:nextProject,
      taskId:nextTaskId,
      receiptStatus:nextReceiptStatus,
      duplicate:Boolean(row?.duplicate),
      errorCode:resolved.errorCode || null,
      failureDiagnostic:resolved.failureDiagnostic
    })
  });
  return true;
}
async function listOnlyChatFeedbackTasks(c) {
  if(!c?.token) throw Error('Only Chat 인증 토큰이 없습니다.');
  let response;
  try {
    response=await fetch(onlyChatEndpoint('/api/integrations/for-ai/feedback'),{
      method:'GET',
      headers:{'Authorization':'Bearer '+c.token,'Accept':'application/json'},
      signal:AbortSignal.timeout(15000)
    });
  } catch {
    throw Error('Only Chat 작업 목록 조회 연결 실패');
  }
  if(!response.ok) throw Error('Only Chat HTTP '+response.status);
  let payload;
  try { payload=await response.json(); } catch { throw Error('Only Chat 응답 형식 오류'); }
  if(!payload || typeof payload!=='object' || payload.ok!==true || !Array.isArray(payload.tasks)) {
    throw Error('Only Chat 작업 목록 응답 오류');
  }
  const tasks=payload.tasks.filter(row=>row && typeof row==='object'
    && /^[0-9a-f-]{36}$/i.test(row.feedbackId || '')
    && typeof row.taskId==='string' && row.taskId
    && PROJECT_KEYS.includes(row.project)
    && ['queued','running','paused','waiting'].includes(row.status))
    .map(row=>({feedbackId:row.feedbackId,taskId:row.taskId,project:row.project,status:row.status,
      ...(typeof row.sessionId==='string' ? {sessionId:row.sessionId} : {}),
      ...(typeof row.updatedAt==='string' ? {updatedAt:row.updatedAt} : {})}));
  return {tasks,count:tasks.length};
}
async function markUpstreamTriaged(feedbackId) {
  await api('/api/schedule-feedback/'+encodeURIComponent(feedbackId),'PATCH',{status:'triaged',memo:'For AI Mac 수신: '+feedbackId});
}
async function retryAcceptedTriages() {
  const rows=read(JOURNAL,{});
  let latestError=null;
  for(const row of Object.values(rows)) {
    const live=config();
    if(!live.enabled || !live.paired || !live.token) break;
    if(!row || !row.accepted || row.triaged || !/^[0-9a-f-]{36}$/i.test(row.id || '')) continue;
    try {
      await markUpstreamTriaged(row.id);
      updateRow(row.id,{triaged:true,triagedAt:new Date().toISOString()});
    } catch(e) {
      if(/^Blue Cloud HTTP (401|403|429)/.test(e.message)) throw e;
      if(/^Blue Cloud HTTP 404\b/.test(e.message)) {
        updateRow(row.id,{triaged:true,triagedAt:new Date().toISOString(),triageNote:'upstream_not_found'});
        continue;
      }
      latestError=e.message;
    }
  }
  return latestError;
}
async function pollReceipts(c=config()) {
  if(!c.enabled || !c.paired || !c.token) return null;
  const rows=read(JOURNAL,{});
  let latestError=null;
  for(const row of Object.values(rows)) {
    const live=config();
    if(!live.enabled || !live.paired || !live.token) break;
    if(!row || !row.accepted || !/^[0-9a-f-]{36}$/i.test(row.id || '')) continue;
    if(row.status==='review_ready' || mapReceiptStatus(row.receiptStatus)==='review_ready') continue;
    try {
      const meta=await getOnlyChatFeedbackStatus(row.id, live);
      syncLocalReceiptFromStatus(row.id,meta,{requireExisting:false});
    } catch(e) {
      latestError=e.message;
      const existingMapped=row.status && ['failed','blocked','interrupted'].includes(row.status)
        ? row.status
        : mapReceiptStatus(row.receiptStatus);
      const existingDiag=safeFailureDiagnostic(row.failureDiagnostic);
      const resolved=resolveTerminalFailureDiagnostics({
        mappedStatus:existingMapped,
        failureDiagnostic:existingDiag,
        errorCode:row.remoteErrorCode || row.errorCode,
        outcomeCode:row.outcomeCode
      });
      updateRow(row.id,{
        lastPolledAt:new Date().toISOString(),
        lastPollError:e.message,
        ...(resolved.errorCode && !row.remoteErrorCode?{remoteErrorCode:resolved.errorCode}:{}),
        ...(resolved.failureDiagnostic && !existingDiag?{failureDiagnostic:resolved.failureDiagnostic}:{})
      });
    }
  }
  return latestError;
}
async function scan() {
  if(isAutoForAiPaused()) return state();
  let c=config();
  if(c.paired && c.retryAt && Date.now()>=c.retryAt){delete c.retryAt;c.enabled=true;writeConfig(c);}
  if(!c.enabled || !c.paired || !c.token) return state();
  const lock=path.join(DATA,'worker.lock');
  try {fs.mkdirSync(lock,{mode:0o700});} catch(e) {if(e.code==='EEXIST')return state(); throw e;}
  fs.writeFileSync(path.join(lock,'pid'),String(process.pid),{mode:0o600});
  try {
    let latestError=null;
    const pollError=await pollReceipts(c);
    if(pollError) latestError=pollError;
    c=config();
    if(!c.enabled || !c.paired || !c.token) return state();
    const triageError=await retryAcceptedTriages();
    if(triageError) latestError=triageError;
    const items=[];
    for(const appId of ['for_ai', ...OWNER_APP_IDS]) {
      try { for(const it of ((await api('/api/schedule-feedback/summary?appId='+appId+'&status=new&order=oldest&limit=10')).items || [])) items.push(it); }
      catch(e) {
        if(appId==='for_ai' || /^Blue Cloud HTTP (401|403|429)/.test(e.message)) throw e;
        if(!/^Blue Cloud HTTP 404\b/.test(e.message)) latestError=e.message;
      }
    }
    const mode=feedbackMode();
    for(const summary of items) {
      const live=config();
      if(!live.enabled || !live.paired || !live.token) break;
      if(!/^[0-9a-f-]{36}$/i.test(summary?.id || '')) continue;
      const existing=read(JOURNAL,{})[summary.id];
      if(existing) {
        if(existing.accepted) {
          if(!existing.triaged) {
            try {
              await markUpstreamTriaged(summary.id);
              updateRow(summary.id,{triaged:true,triagedAt:new Date().toISOString()});
            } catch(e) {
              if(/^Blue Cloud HTTP (401|403|429)/.test(e.message)) throw e;
              latestError=e.message;
            }
          }
          continue;
        }
        if(existing.status==='needs_project' && (!existing.project || !Array.isArray(live.scopes) || !live.scopes.includes(existing.project))) continue;
        if(existing.retryable!==true && existing.status!=='needs_project' && !(existing.status==='inbox' && mode==='auto')) continue;
      }
      const item=(await api('/api/schedule-feedback/'+encodeURIComponent(summary.id))).item;
      if(!item || item.id!==summary.id || !trusted(item, live)) continue;
      const expected=expectedCloudIdentity(live);
      if(!expected || (live.cloudIdentity && (live.cloudIdentity.username!==expected.username || live.cloudIdentity.cloudUserId!==expected.cloudUserId))) continue;
      const route=routeFor(item,live);
      if(route==='ignore' || route==='other_device') continue;
      const project=projectFor(item);
      if(!project || !Array.isArray(live.scopes) || !live.scopes.includes(project)) {
        updateRow(item.id,{
          id:item.id,
          feedbackId:item.id,
          createdAt:item.createdAt || null,
          project:project || 'for_ai',
          status:'needs_project',
          accepted:false,
          triaged:false,
          retryable:false,
          result:`허용되지 않은 프로젝트 범위(${project || 'unknown'})여서 Only Chat으로 전달하지 않았습니다.`
        });
        continue;
      }
      if(mode==='inbox' && OWNER_APP_IDS.includes(item.appId)) {
        updateRow(item.id,{id:item.id,feedbackId:item.id,createdAt:item.createdAt || null,project,appId:item.appId,delivery:'inbox',
          accepted:false,triaged:false,retryable:false,status:'inbox',result:`수신함에 보관됨(자동 전달 꺼짐) · project=${project}`});
        continue;
      }
      let receipt;
      try {
        receipt=await postOnlyChatFeedback(item,project,live);
      } catch(e) {
        latestError=e.message;
        updateRow(item.id,{
          id:item.id,
          feedbackId:item.id,
          createdAt:item.createdAt || null,
          project,
          delivery:'only_chat',
          accepted:false,
          triaged:false,
          retryable:true,
          status:'failed',
          attempts:(existing?.attempts || 0)+1,
          lastError:e.message,
          result:`Only Chat 전달 실패(재시도 대기) · project=${project} · ${e.message}`
        });
        continue;
      }
      updateRow(item.id,{
        id:item.id,
        feedbackId:item.id,
        createdAt:item.createdAt || null,
        project,
        delivery:'only_chat',
        accepted:true,
        duplicate:receipt.duplicate,
        taskId:receipt.taskId,
        status:mapReceiptStatus(receipt.receiptStatus),
        receiptStatus:receipt.receiptStatus,
        acceptedAt:existing?.acceptedAt || new Date().toISOString(),
        ...(isTerminalReceiptStatus(receipt.receiptStatus)?{completedAt:new Date().toISOString()}:{}),
        triaged:Boolean(existing?.triaged),
        retryable:false,
        attempts:(existing?.attempts || 0)+1,
        lastError:null,
        ...(receipt.errorCode?{remoteErrorCode:receipt.errorCode}:{}),
        ...(receipt.failureDiagnostic?{failureDiagnostic:receipt.failureDiagnostic}:{}),
        result:formatReceiptSummary({project,taskId:receipt.taskId,receiptStatus:receipt.receiptStatus,duplicate:receipt.duplicate,errorCode:receipt.errorCode||null,failureDiagnostic:receipt.failureDiagnostic||null})
      });
      try {
        await markUpstreamTriaged(item.id);
        updateRow(item.id,{triaged:true,triagedAt:new Date().toISOString()});
      } catch(e) {
        if(/^Blue Cloud HTTP (401|403|429)/.test(e.message)) throw e;
        latestError=e.message;
      }
    }
    writeConfig({...config(),lastCheck:new Date().toISOString(),error:latestError});
  } catch(e) {const current=config();const rateLimited=/^Blue Cloud HTTP 429/.test(e.message);
    const delay=e.retryAfterMs || 20*60*1000;
    writeConfig({...current,error:rateLimited?`Blue Cloud HTTP429 · ${Math.ceil(delay/60000)}분간 호출을 멈춘 뒤 자동 재개합니다.`:e.message,
      ...(rateLimited?{retryAt:Date.now()+delay}:{}),
      enabled:/^Blue Cloud HTTP (401|403|429)/.test(e.message)?false:current.enabled});}
  finally {fs.rmSync(lock,{recursive:true,force:true});}
  return state();
}
function recover() {
  const lock=path.join(DATA,'worker.lock');
  if(fs.existsSync(lock)) {
    const pid=Number(fs.readFileSync(path.join(lock,'pid'),'utf8'));
    try {process.kill(pid,0);return false;} catch(e) {if(e.code!=='ESRCH')return false;}
    fs.rmSync(lock,{recursive:true,force:true});
  }
  const rows=read(JOURNAL,{});
  for(const r of Object.values(rows)) if(r.status==='running' && !r.accepted) {
    if(r.agentPid) {try {process.kill(r.agentPid,0);return false;}catch(e){if(e.code!=='ESRCH')return false;}}
    r.status='interrupted';r.result='이전 실행이 중단됐습니다. 자동 재실행하지 않았습니다.';
  }
  write(JOURNAL,rows); return true;
}
const toolDefinitions=[
  {name:'connect',description:'Pair this local Codex plugin with For AI Mac using a single-use5minute code.',inputSchema:{type:'object',properties:{code:{type:'string'}},required:['code'],additionalProperties:false}},
  {name:'status',description:'Read paired Mac connection and request results.',inputSchema:{type:'object',properties:{},additionalProperties:false}},
  {name:'feedback_queue',description:'Read the complete local untriaged feedback-receipt queue across connected apps. Returns bounded metadata only; never calls Blue Cloud or returns feedback bodies.',inputSchema:{type:'object',properties:{project:{type:'string',enum:PROJECT_KEYS},maxResults:{type:'integer',minimum:1,maximum:100}},additionalProperties:false}},
  {name:'notes_list',description:'Search the verified paired For AI Blue Cloud account notes. Returns titles and short previews only.',inputSchema:{type:'object',properties:{query:{type:'string'},maxResults:{type:'integer',minimum:1,maximum:100}},additionalProperties:false}},
  {name:'note_read',description:'Read one For AI note by exact ID. Inline attachment data is omitted.',inputSchema:{type:'object',properties:{noteId:{type:'string',pattern:'^[A-Za-z0-9_-]{3,96}$'}},required:['noteId'],additionalProperties:false}},
  {name:'note_read_changes',description:'Read the latest note once, then return only its changed title, one changed body span, and attachment metadata changes. The private local baseline expires after seven days; reset=true returns the full note and replaces it.',inputSchema:{type:'object',properties:{noteId:{type:'string',pattern:'^[A-Za-z0-9_-]{3,96}$'},reset:{type:'boolean'}},required:['noteId'],additionalProperties:false}},
  {name:'note_attachment_read',description:'Read one exact image attachment from a note in the verified paired account. The image is limited to 2 MiB; binary data is returned as base64 with SHA-256.',inputSchema:{type:'object',properties:{noteId:{type:'string',pattern:'^[A-Za-z0-9_-]{3,96}$'},attachmentId:{type:'string',pattern:'^[A-Za-z0-9_-]{3,96}$'}},required:['noteId','attachmentId'],additionalProperties:false}},
  {name:'note_create',description:'Create a text-only For AI note in the verified paired account. Reuse the same requestId to make retries idempotent; never edits or deletes existing notes.',inputSchema:{type:'object',properties:{requestId:{type:'string',pattern:'^[A-Za-z0-9_-]{8,96}$'},title:{type:'string',maxLength:1000},body:{type:'string',maxLength:500000}},required:['requestId','title','body'],additionalProperties:false}},
  {name:'todos_query',description:'Extract deduplicated, project-filtered TODO checklist items from For AI notes (local-first Mac plist with cloud fallback, filtering locally triaged items by default) without downloading or dumping full note bodies.',inputSchema:{type:'object',properties:{project:{type:'string',enum:[...PROJECT_KEYS,'other']},noteId:{type:'string',pattern:'^[A-Za-z0-9_-]{3,96}$'},query:{type:'string'},onlyUnchecked:{type:'boolean'},dedupe:{type:'boolean'},includeBoilerplate:{type:'boolean'},includeTriaged:{type:'boolean'},limit:{type:'integer',minimum:1,maximum:100},offset:{type:'integer',minimum:0},source:{type:'string',enum:['auto','local','cloud']}},additionalProperties:false}},
  {name:'todo_toggle',description:'Toggle checklist item(s) (- [ ] <-> - [x]) in a For AI note using compare-and-swap expectedRevision on Blue Cloud, with automatic local triage fallback when Blue Cloud is rate-limited or unavailable.',inputSchema:{type:'object',properties:{noteId:{type:'string',pattern:'^[A-Za-z0-9_-]{3,96}$'},matchText:{type:'string',minLength:1,maxLength:400},lineNumber:{type:'integer',minimum:1},checked:{type:'boolean'},expectedRevision:{type:'integer',minimum:0},dedupeAllMatches:{type:'boolean'},completionNote:{type:'string',maxLength:120},localFallback:{type:'boolean'}},required:['noteId'],additionalProperties:false}},
  {name:'todo_triage',description:'Batch-mark For AI TODO items in the Mac local triage ledger as done, blocked_external, skipped, or open so already-implemented, duplicate, or externally-blocked items do not stall the queue even when For AI.app is running or Blue Cloud returns 429.',inputSchema:{type:'object',properties:{items:{type:'array',minItems:1,maxItems:200,items:{type:'object',properties:{itemHash:{type:'string',pattern:'^[a-f0-9]{12}$'},noteId:{type:'string',pattern:'^[A-Za-z0-9_-]{3,96}$'},matchText:{type:'string',minLength:1,maxLength:400},status:{type:'string',enum:['done','blocked_external','skipped','open']},reason:{type:'string',maxLength:120},note:{type:'string',maxLength:240}},required:['status'],additionalProperties:false}}},required:['items'],additionalProperties:false}},
  {name:'draft_read',description:'Read the verified paired account For AI cloud draft. Returns title and body but only attachment metadata, never image data.',inputSchema:{type:'object',properties:{},additionalProperties:false}},
  {name:'draft_write',description:'Save a For AI cloud draft only when expectedRevision still matches the current server revision. Preserves current images/deviceId and verifies the write by reading it back. Returns metadata only.',inputSchema:{type:'object',properties:{expectedRevision:{type:'integer',minimum:0},title:{type:'string',maxLength:1000},body:{type:'string',maxLength:500000}},required:['expectedRevision','title','body'],additionalProperties:false}},
  {name:'feedback_list',description:'List recent feedback metadata for the verified paired Blue Cloud account; message text is omitted.',inputSchema:{type:'object',properties:{maxResults:{type:'integer',minimum:1,maximum:50}},additionalProperties:false}},
  {name:'feedback_read',description:'Read one exact feedback item for the verified paired Blue Cloud account by ID.',inputSchema:{type:'object',properties:{feedbackId:{type:'string',pattern:'^[0-9a-fA-F-]{36}$'}},required:['feedbackId'],additionalProperties:false}},
  {name:'request_status',description:'Read the Only Chat receipt for one For AI feedback ID without returning the full request journal.',inputSchema:{type:'object',properties:{feedbackId:{type:'string',pattern:'^[0-9a-fA-F-]{36}$'}},required:['feedbackId'],additionalProperties:false}},
  {name:'feedback_triage',description:'Record a review disposition for one terminal For AI receipt in this Mac connector journal. This does not change or delete the original server feedback; the optional short note is redacted and never includes the feedback body.',inputSchema:{type:'object',properties:{feedbackId:{type:'string',pattern:'^[0-9a-fA-F-]{36}$'},disposition:{type:'string',enum:['reviewed_no_change','needs_information','action_taken','deferred']},note:{type:'string',maxLength:1000}},required:['feedbackId','disposition'],additionalProperties:false}},
  {name:'feedback_tasks',description:'List active For AI tasks accepted by Only Chat, scoped to the paired connection projects; returns IDs and status only, not feedback text.',inputSchema:{type:'object',properties:{},additionalProperties:false}},
  {name:'set_feedback_mode',description:'Set whether paired feedback is processed automatically or kept in the Only Chat inbox.',inputSchema:{type:'object',properties:{mode:{type:'string',enum:['auto','inbox']}},required:['mode'],additionalProperties:false}},
  {name:'pause',description:'Pause automatic For AI request intake on this Mac.',inputSchema:{type:'object',properties:{},additionalProperties:false}},
  {name:'resume',description:'Resume automatic For AI request intake when the existing Blue Cloud rate-limit wait has cleared.',inputSchema:{type:'object',properties:{},additionalProperties:false}},
  {name:'receive_now',description:'Ask the paired Mac worker to check authenticated For AI requests now.',inputSchema:{type:'object',properties:{},additionalProperties:false}}
];
function serve() {
  const c=config(); if(!c.uiToken)write(CONFIG,{...c,uiToken:crypto.randomBytes(32).toString('hex')});
  const server=http.createServer(async(req,res)=>{
    res.setHeader('Content-Type','application/json');res.setHeader('Cache-Control','no-store');
    if(req.headers.authorization!=='Bearer '+config().uiToken || req.headers.origin){res.writeHead(403);res.end('{}');return;}
    try {
      if(req.method==='GET' && req.url==='/status'){res.end(JSON.stringify(state()));return;}
      if(req.method==='GET' && req.url==='/cloud-session'){res.end(JSON.stringify(await linkedCloudSession()));return;}
      if(req.method==='DELETE' && req.url==='/cloud-token-mirror'){res.end(JSON.stringify({ok:true,cleared:clearMirroredBlueCloudToken()}));return;}
      if(req.method!=='POST'){res.writeHead(404);res.end('{}');return;}
      let raw='';for await(const chunk of req){raw+=chunk;if(raw.length>4096)throw Error('요청이 너무 큽니다.');}
      const body=JSON.parse(raw || '{}');let result;
      if(req.url==='/code')result=newCode(body.scopes);
      else if(req.url==='/cloud-token-mirror'){const tok=typeof body.token==='string'?body.token.trim():'';if(!tok)throw Error('token is required');result={ok:mirrorBlueCloudToken(tok)};}
      else if(req.url==='/enable'){authorize();if(config().retryAt>Date.now())throw Error('요청 제한 대기 중입니다. 재개 시각까지 추가 호출하지 않습니다.');writeConfig({...config(),enabled:true});result=state();}
      else if(req.url==='/pause'){const c=config();delete c.retryAt;writeConfig({...c,enabled:false});result=state();}
      else if(req.url==='/disconnect'){const c=config();delete c.token;delete c.pending;delete c.retryAt;writeConfig({...c,enabled:false,paired:false,scopes:[]});result=state();}
      else if(req.url==='/feedback-mode')result=setFeedbackMode(body.mode);
      else if(req.url==='/scan'){authorize();write(path.join(DATA,'scan.json'),{requested:true});result={queued:true};}
      else throw Error('지원하지 않는 요청');
      res.end(JSON.stringify(result));
    }catch(e){res.writeHead(400);res.end(JSON.stringify({error:e.message}));}
  });
  server.listen(49637,'127.0.0.1');
  server.on('error',e=>{console.error(e.code);process.exit(1);});
}
function mcp() {
  const lines=readline.createInterface({input:process.stdin});
  lines.on('line',async line=>{
    let msg;try {msg=JSON.parse(line);if(msg.id===undefined)return;
      let result;
      if(msg.method==='initialize') result={protocolVersion:'2024-11-05',capabilities:{tools:{}},serverInfo:{name:'for-ai-connector',version:'0.5.2'}};
      else if(msg.method==='tools/list')result={tools:toolDefinitions};
      else if(msg.method==='tools/call') {try {const n=msg.params.name;let value;
        if(n==='connect')value=connect(msg.params.arguments?.code);
        else if(n==='pause'){const c=config();delete c.retryAt;writeConfig({...c,enabled:false});value=state();}
        else {authorize();if(n==='status')value=state();else if(n==='feedback_queue')value=feedbackQueue(msg.params.arguments?.project,msg.params.arguments?.maxResults??100);else if(n==='notes_list')value=await listForAiNotes(msg.params.arguments?.query,msg.params.arguments?.maxResults);else if(n==='note_read')value=await readForAiNote(msg.params.arguments?.noteId);else if(n==='note_read_changes')value=await readForAiNoteChanges(msg.params.arguments?.noteId,msg.params.arguments?.reset===true);else if(n==='note_attachment_read')value=await readForAiNoteAttachment(msg.params.arguments?.noteId,msg.params.arguments?.attachmentId);else if(n==='note_create')value=await createForAiTextNote(msg.params.arguments?.requestId,msg.params.arguments?.title,msg.params.arguments?.body);else if(n==='todos_query')value=await queryForAiTodos(msg.params.arguments||{});else if(n==='todo_toggle')value=await toggleForAiTodo(msg.params.arguments||{});else if(n==='todo_triage')value=triageForAiTodos(msg.params.arguments||{});else if(n==='draft_read')value=await readForAiDraft();else if(n==='draft_write')value=await writeForAiDraft(msg.params.arguments?.expectedRevision,msg.params.arguments?.title,msg.params.arguments?.body);else if(n==='feedback_list')value=await listForAiFeedback(msg.params.arguments?.maxResults??20);else if(n==='feedback_read')value=await readForAiFeedback(msg.params.arguments?.feedbackId);else if(n==='request_status')value=await getOnlyChatFeedbackStatus(msg.params.arguments?.feedbackId,config());else if(n==='feedback_triage')value=triageFeedback(msg.params.arguments?.feedbackId,msg.params.arguments?.disposition,msg.params.arguments?.note);else if(n==='feedback_tasks')value=await listOnlyChatFeedbackTasks(config());else if(n==='set_feedback_mode')value=setFeedbackMode(msg.params.arguments?.mode);else if(n==='resume'){if(config().retryAt>Date.now())throw Error('요청 제한 대기 중입니다.');writeConfig({...config(),enabled:true});value=state();}else if(n==='receive_now'){write(path.join(DATA,'scan.json'),{requested:true});value={queued:true};}else throw Error('Unknown tool');}
        result={content:[{type:'text',text:JSON.stringify(value)}]};
      }catch(e){result={isError:true,content:[{type:'text',text:e.message}]};}}
      else {process.stdout.write(JSON.stringify({jsonrpc:'2.0',id:msg.id,error:{code:-32601,message:'Method not found'}})+'\n');return;}
      process.stdout.write(JSON.stringify({jsonrpc:'2.0',id:msg.id,result})+'\n');
    }catch(e){if(msg?.id!==undefined)process.stdout.write(JSON.stringify({jsonrpc:'2.0',id:msg.id,error:{code:-32603,message:'Request failed'}})+'\n');}
  });
}
async function main(args) {
  const [cmd,...rest]=args;
  if(cmd==='mcp') return mcp();
  if(cmd==='worker') {syncOnlyChatConnection(config());try{const auth=loadCredentialHelper();const b=auth.adminBearer();if(b?.value)mirrorBlueCloudToken(b.value);}catch{}if(!recover())return;serve();for(;;){if(!isAutoForAiPaused() && await isOnlyChatRunning()){await scan();}for(let i=0;i<30;i++){await new Promise(r=>setTimeout(r,2000));const wake=path.join(DATA,'scan.json');if(fs.existsSync(wake)){fs.unlinkSync(wake);break;}}}}
  let result;
  if(cmd==='status')result=state();
  else if(cmd==='code')result=newCode(rest.length?rest:PROJECT_KEYS);
  else if(cmd==='device-id')result=setDeviceId(rest[0]);
  else if(cmd==='feedback-mode')result=rest[0]?setFeedbackMode(rest[0]):{feedbackMode:feedbackMode()};
  else if(cmd==='connect')result=connect(rest[0]);
  else if(cmd==='enable') {authorize();if(config().retryAt>Date.now())throw Error('요청 제한 대기 중입니다.');writeConfig({...config(),enabled:true});result=state();}
  else if(cmd==='pause') {const c=config();delete c.retryAt;writeConfig({...c,enabled:false});result=state();}
  else if(cmd==='disconnect'){const c=config();delete c.token;delete c.pending;delete c.retryAt;writeConfig({...c,enabled:false,paired:false,scopes:[]});result=state();}
  else if(cmd==='scan'){authorize();write(path.join(DATA,'scan.json'),{requested:true});result={queued:true};}
  else throw Error('Unknown command');
  process.stdout.write(JSON.stringify(result));
}
module.exports={
  projectFor,trusted,targetsThisDevice,routeFor,launchMoasis,newCode,setDeviceId,connect,authorize,state,write,read,
  feedbackMode,setFeedbackMode,APP_PROJECT,OWNER_APP_IDS,
  CONFIG,JOURNAL,DATA,ONLY_CHAT_API,ONLY_CHAT_DATA_DIR,ONLY_CHAT_CONNECTION_FILE,BLUECLOUD_TOKEN_MIRROR,mirrorBlueCloudToken,clearMirroredBlueCloudToken,syncOnlyChatConnection,writeConfig,scan,recover,main,api,linkedCloudSession,
  postOnlyChatFeedback,getOnlyChatFeedbackStatus,pollReceipts,mapReceiptStatus,isTerminalReceiptStatus,parseOnlyChatReceipt,feedbackQueue,
  fetchAccountChainPayload,resolveAccountChainModel,ACCOUNT_CHAIN_RESOLUTIONS_FILE
  ,safeFailureDiagnostic,formatReceiptSummary,listForAiFeedback,readForAiFeedback,readForAiNoteAttachment,triageFeedback,
  readLocalPlistNotes,inferProjectForNote,extractNoteProjectMetadata,normalizeProjectSlug,isNoteDeleted,buildDeletedNoteMap,isBoilerplateTodoText,extractTodosFromNotes,queryForAiTodos,toggleForAiTodo,triageForAiTodos,readTodoTriage,TODO_TRIAGE_FILE,invalidateNotesCache,PROJECTS,PROJECT_KEYS
};
if(require.main===module)main(process.argv.slice(2)).catch(e=>{console.error(e.message);process.exitCode=1;});
