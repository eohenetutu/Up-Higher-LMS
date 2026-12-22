// Supabase Edge Function "class-emails": sends the learner emails that database/021_emails.sql has queued.
// Deploy with "Verify JWT" off: the database calls it with its own key (x-email-key), which the database checks.
// Secrets to set on the function, never in this public repository: GMAIL_USER and GMAIL_APP_PASSWORD.
import nodemailer from 'npm:nodemailer@10.6.4';

const PORTAL='https://eohenetutu.github.io/Up-Higher-LMS/',CLASS='DWC Foundational Class';
const esc=s=>String(s??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const when=s=>new Date(s).toLocaleString('en-GB',{timeZone:'Africa/Accra',weekday:'long',day:'numeric',month:'long',hour:'2-digit',minute:'2-digit'})+' (Ghana time)';
const label=i=>`Session ${i.session}: ${i.title}`;

// Each email is a subject, paragraphs, an optional list, and a button to the portal.
export function compose(m){
 // A test may use a session with no deadline yet, so it shows tomorrow's date.
 const items=m.test?m.items.map(x=>({...x,dueAt:x.dueAt||new Date(Date.now()+864e5).toISOString()})):m.items,one=items.length===1,i=items[0],hello=`Hello ${m.name},`;
 const dueDate=x=>x.dueAt?[`Due date: ${when(x.dueAt)}`]:[],withDue=x=>[label(x),...dueDate(x)].join('. ');
 const mail={
  welcome:()=>({subject:`Welcome to the ${CLASS}`,button:'Open the class portal',
   text:[hello,`You have been added to the ${CLASS}. After each live lesson on Google Meet, you complete a short assignment on the class portal, and your facilitator sends you personal feedback there.`,'To sign in:'],
   list:['Open the class portal with the button below.',`Enter this email address: ${m.to}`,'We will email you a code. Type it into the portal and you are in. There is no password to remember.'],
   after:['If the code does not arrive within a minute, check your spam folder.']}),
  opened:()=>({subject:one?`Your assignment is open: ${i.title}`:`${items.length} assignments are open`,button:one?'Open the assignment':'See your assignments',
   text:[hello,...(one?[`The assignment for ${label(i)} is now open.`,...dueDate(i)]:['These assignments are now open:'])],list:one?[]:items.map(withDue),
   after:[`${one?'It has':'Each has'} four questions and takes about 15 to 20 minutes. Your answers save as you type, so you can stop and come back.`]}),
  due:()=>({subject:one?`Reminder: ${i.title} is due soon`:'Reminder: assignments due soon',button:one?'Finish the assignment':'See your assignments',
   text:[hello,...(one?[`The assignment for ${label(i)} is due soon, and you have not handed it in yet.`,...dueDate(i)]:['You have not handed in these assignments yet:'])],list:one?[]:items.map(withDue),
   after:['If you have started, your saved answers are waiting for you.']}),
  feedback:()=>{const revise=one&&i.revise;return {subject:revise?`Please revise your assignment: ${i.title}`:'Your feedback is ready',button:revise?'Read the feedback and revise':'Read your feedback',
   text:[hello,one?`Your facilitator has read your work for ${label(i)}${revise?' and asked you to revise it.':' and your feedback is ready.'}`:'Your facilitator has sent back your work for:'],list:one?[]:items.map(x=>label(x)+(x.revise?' (please revise)':'')),
   after:[revise?'Sign in to read what to change, then hand it in again.':'Sign in to read it. You can then accept your score, or say if you think a mark was misread.']};}
 }[m.kind]();
 if(m.test){mail.subject='[Test] '+mail.subject;mail.after.push('This is a test sent only to you, the class admin. Learners did not receive it.');}
 const foot=`You are receiving this because you are enrolled in the ${CLASS}. Reply to this email if you need help.`;
 const p=t=>`<p style="margin:0 0 16px">${t.startsWith('Due date: ')?`<strong>${esc(t)}</strong>`:esc(t)}</p>`,tag=m.kind==='welcome'?'ol':'ul';
 return {subject:mail.subject,
  text:[...mail.text,...(mail.list.length?[mail.list.map((t,n)=>(tag==='ol'?n+1+'. ':'- ')+t).join('\n')]:[]),...mail.after,`${mail.button}: ${PORTAL}`,foot].join('\n\n'),
  html:`<!doctype html><html lang="en"><body style="margin:0;background:#f6f3fb;padding:24px 12px;font-family:Arial,Helvetica,sans-serif;font-size:16px;line-height:1.55;color:#241b35"><div style="max-width:540px;margin:0 auto;background:#ffffff;border-radius:12px;padding:28px"><p style="margin:0 0 20px;font-weight:bold;color:#5b3a9b">${CLASS}</p>${mail.text.map(p).join('')}${mail.list.length?`<${tag} style="margin:0 0 16px;padding-left:22px">${mail.list.map(t=>`<li style="margin-bottom:8px">${esc(t)}</li>`).join('')}</${tag}>`:''}${mail.after.map(p).join('')}<p style="margin:24px 0"><a href="${PORTAL}" style="display:inline-block;background:#5b3a9b;color:#ffffff;text-decoration:none;font-weight:bold;padding:12px 22px;border-radius:8px">${esc(mail.button)}</a></p><p style="margin:0;font-size:13px;color:#6b6479">${foot}</p></div></body></html>`};
}

// What the admin reads on the Reminder emails page. "wait" means the mailbox itself failed, so everything is tried again later.
export function explain(e){
 if(e.code==='EAUTH')return {wait:true,error:'Gmail refused the class address or its app password. Check the two secrets in Supabase.'};
 if(e.code==='EENVELOPE'&&e.responseCode!==550)return {wait:false,error:'Gmail did not accept this email address.'};
 if(e.responseCode===550&&/limit|quota/i.test(e.message||''))return {wait:true,error:'Gmail’s daily sending limit was reached. The rest will be tried again.'};
 if(e.responseCode>=500)return {wait:false,error:'Gmail refused this email: '+String(e.response||e.message).slice(0,200)};
 return {wait:true,error:'Gmail could not be reached. This will be tried again.'};
}

export async function run(key,env,transport){
 const service=env('SUPABASE_SERVICE_ROLE_KEY')||JSON.parse(env('SUPABASE_SECRET_KEYS')||'{}').default;
 const rpc=async(name,args)=>{const r=await fetch(`${env('SUPABASE_URL')}/rest/v1/rpc/${name}`,{method:'POST',headers:{apikey:service,Authorization:'Bearer '+service,'Content-Type':'application/json'},body:JSON.stringify(args)});
  if(!r.ok)throw Object.assign(Error(`${name}: ${r.status}`),{status:r.status});return r.status===204?null:r.json();};
 const messages=await rpc('fc_email_claim',{p_key:key});
 if(!messages.length)return {sent:0,failed:0};
 const user=env('GMAIL_USER'),pass=(env('GMAIL_APP_PASSWORD')||'').replace(/\s/g,'');
 const count={sent:0,failed:0};let down=null;
 const mailer=user&&pass?transport({host:'smtp.gmail.com',port:465,secure:true,auth:{user,pass},pool:true,maxConnections:1,connectionTimeout:15000,socketTimeout:20000}):null;
 if(!mailer)down={wait:true,error:'The class Gmail is not set up in Supabase yet.'};
 const started=Date.now();
 for(const m of messages){
  let result;
  // Stop before Supabase's time limit; what is left goes back in the queue.
  if(!down&&Date.now()-started>90000)down={wait:true,error:null};
  if(down)result={ids:m.ids,ok:false,...down};
  else try{await mailer.sendMail({from:{name:CLASS,address:user},to:{name:m.name,address:m.to},...compose(m)});result={ids:m.ids,ok:true};}
  catch(e){const why=explain(e);if(why.wait)down=why;result={ids:m.ids,ok:false,...why};}
  count[result.ok?'sent':'failed']++;
  // Reported one at a time, so a crash cannot make the ones already sent go out again.
  await rpc('fc_email_done',{p_key:key,p_results:[result]});
 }
 mailer?.close();
 return count;
}

globalThis.Deno?.serve(async req=>{
 try{return Response.json(await run(req.headers.get('x-email-key')||'',k=>Deno.env.get(k),o=>nodemailer.createTransport(o)));}
 catch(e){console.error(e.message);return Response.json({error:'Could not send'},{status:[401,403].includes(e.status)?403:500});}
});
