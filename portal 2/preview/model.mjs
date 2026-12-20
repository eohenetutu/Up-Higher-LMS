export let limits=[3,2,3,2];
export function setLimits(values){limits=[...values];}
export function seed(){return {version:1,release:{mode:'closed',selected:[],openAt:'',dueAt:''},people:[{id:'learner-01',name:'Learner 01',email:'learner01@example.com'},{id:'learner-02',name:'Learner 02',email:'learner02@example.com'}],submissions:{},attendance:{},reviews:{},meeting:new Date().toISOString().slice(0,10)};}
export function access(release,id,now=Date.now()){
  if(release.mode==='all')return true;
  if(release.mode==='selected')return release.selected.includes(id);
  if(release.mode==='scheduled')return Boolean(release.openAt)&&Number.isFinite(Date.parse(release.openAt))&&now>=Date.parse(release.openAt);
  return false;
}
export function blank(){return {status:'draft',answers:['','','',''],scores:['','','',''],feedback:'',history:[],published:null};}
export function saveAnswers(state,id,answers){
  if(!access(state.release,id))throw Error('This assignment is not open for this learner.');
  const s=state.submissions[id]||blank();
  if(!['draft','revision_requested'].includes(s.status))throw Error('This response has already been submitted.');
  if(answers.length!==4||answers.some(a=>typeof a!=='string'||a.length>3000))throw Error('Please use four answers of no more than 3,000 characters each.');
  s.answers=answers;state.submissions[id]=s;return s;
}
export function submit(state,id,answers,now=new Date().toISOString()){
  if(answers.some(a=>!a.trim()))throw Error('Please answer all four questions before submitting.');
  const s=saveAnswers(state,id,answers);
  s.status='submitted';s.submittedAt=now;s.late=Boolean(state.release.dueAt)&&Date.parse(now)>Date.parse(state.release.dueAt);
  s.history.push({answers:[...answers],submittedAt:now});s.scores=['','','',''];s.feedback='';return s;
}
export function grade(state,id,scores,feedback,action='save'){
  const s=state.submissions[id];if(!s||s.status!=='submitted')throw Error('Choose a submitted response to mark.');
  if(scores.length!==4)throw Error('Enter a score for each question.');
  scores.forEach((v,i)=>{if(v!==''&&(!Number.isInteger(Number(v))||Number(v)<0||Number(v)>limits[i]))throw Error('A question score is outside its allowed range.');});
  if(action!=='save'&&(scores.some(v=>v==='')||!feedback.trim()))throw Error('Complete all scores and add feedback before returning.');
  s.scores=[...scores];s.feedback=feedback;
  if(action!=='save'){s.published={scores:scores.map(Number),feedback,returnedAt:new Date().toISOString()};s.status=action==='revise'?'revision_requested':'returned';}
  return s;
}
export function saveAttendance(state,date,rows){
  if(!/^\d{4}-\d{2}-\d{2}$/.test(date))throw Error('Choose a meeting date.');
  const allowed=['unmarked','present','late','absent','excused'];
  for(const [id,r] of Object.entries(rows)){if(!state.people.some(p=>p.id===id)||!allowed.includes(r.status))throw Error('Invalid attendance entry.');}
  state.attendance[date]=structuredClone(rows);
}
export function saveReview(state,date,data){
  if(!date||!data.start||!data.end||data.end<=data.start)throw Error('Enter a meeting date and a finish time after the start time.');
  if(!data.evidence.trim()||!data.change.trim())throw Error('Add learning evidence and one change for next time.');
  state.reviews[date]={...data,savedAt:new Date().toISOString()};
}
