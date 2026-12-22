// Checks the wording and the error handling of functions/class-emails without sending anything.
import assert from 'node:assert/strict';
import {build} from 'esbuild';
const out=await build({entryPoints:['functions/class-emails/index.ts'],bundle:true,write:false,format:'esm',platform:'neutral',
 plugins:[{name:'no-mail',setup(b){b.onResolve({filter:/^npm:/},a=>({path:a.path,namespace:'none'}));b.onLoad({filter:/.*/,namespace:'none'},()=>({contents:'export default {}'}));}}]});
const {compose,run}=await import('data:text/javascript;base64,'+Buffer.from(out.outputFiles[0].text).toString('base64'));
const item={session:'02',title:'Faith <Towards> God',dueAt:'2027-01-09T18:00:00Z',revise:false},base={to:'ama@example.invalid',name:'Ama <b>',test:false,items:[item]};
for(const kind of ['welcome','opened','due','feedback']){const m=compose({...base,kind});assert.ok(m.subject&&m.text.includes('Hello Ama <b>,')&&m.html.includes('Ama &lt;b&gt;')&&!m.html.includes('<b>')&&!/undefined|null/.test(m.text+m.subject),kind);}
for(const kind of ['opened','due']){const m=compose({...base,kind});assert.match(m.text,/\n\nDue date: Saturday,? 9 January at 18:00 \(Ghana time\)\n\n/);assert.match(m.html,/<strong>Due date: /);}
assert.doesNotMatch(compose({...base,kind:'opened',items:[{...item,dueAt:null}]}).text,/Due date/);
assert.match(compose({...base,kind:'opened',items:[item,{...item,session:'03',title:'Water'}]}).subject,/^2 assignments/);
assert.match(compose({...base,kind:'feedback',items:[{...item,revise:true}]}).subject,/revise/);
assert.match(compose({...base,kind:'due',test:true}).subject,/^\[Test\]/);
assert.doesNotMatch(compose({...base,kind:'due',test:true,items:[{...item,dueAt:null}]}).text,/1970|1 January at 00:00/);

// A small stand-in for the database and for Gmail.
async function go(env,send,messages){const done=[];globalThis.fetch=async(url,o)=>{const b=JSON.parse(o.body);assert.equal(b.p_key,'key');if(url.endsWith('fc_email_claim'))return Response.json(messages);done.push(...b.p_results);return new Response(null,{status:204});};
 const count=await run('key',k=>({SUPABASE_URL:'https://x.invalid',SUPABASE_SERVICE_ROLE_KEY:'s',...env})[k],o=>({sendMail:m=>send(m,o),close(){}}));return {count,done};}
const two=[{...base,kind:'due',ids:[1]},{...base,kind:'feedback',ids:[2,3],to:'kofi@example.invalid'}],gmail={GMAIL_USER:'class@example.invalid',GMAIL_APP_PASSWORD:'abcd efgh'};
let r=await go(gmail,async(m,o)=>{assert.equal(o.auth.pass,'abcdefgh');assert.equal(o.port,465);assert.equal(m.from.address,'class@example.invalid');},two);
assert.deepEqual(r.done,[{ids:[1],ok:true},{ids:[2,3],ok:true}]);
r=await go({},()=>assert.fail('sent without a mailbox'),two);assert.ok(r.done.every(x=>!x.ok&&x.wait&&/not set up/.test(x.error)));
let tries=0;r=await go(gmail,async()=>{tries++;throw Object.assign(Error('no'),{code:'EAUTH',responseCode:535});},two);assert.equal(tries,1);assert.ok(r.done.length===2&&r.done.every(x=>x.wait));
r=await go(gmail,async m=>{if(m.to.address.startsWith('ama'))throw Object.assign(Error('no'),{code:'EENVELOPE',responseCode:553});},two);assert.ok(!r.done[0].ok&&!r.done[0].wait&&r.done[1].ok);
console.log('Emails: wording, escaping and failures pass');
