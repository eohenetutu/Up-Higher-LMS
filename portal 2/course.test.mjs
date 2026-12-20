import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {seed,saveAnswers,submit,grade,setLimits,saveAttendance} from './preview/model.mjs';
const course=JSON.parse(readFileSync(new URL('./preview/assignments.json',import.meta.url)));
assert.deepEqual(course.map(a=>a.session),Array.from({length:17},(_,i)=>String(i).padStart(2,'0')));
const sessions={};
for(const a of course){
 assert.equal(a.questions.length,4);assert.equal(a.questions.reduce((n,q)=>n+q.marks,0),a.totalMarks);
 setLimits(a.questions.map(q=>q.marks));const s=sessions[a.session]=seed();
 assert.throws(()=>saveAnswers(s,'learner-01',['a','','','']),/not open/);
 s.release.mode='all';submit(s,'learner-01',a.questions.map(q=>'Answer '+q.id));
 const scores=a.questions.map(q=>q.marks);
 grade(s,'learner-01',scores,'One strength and one next step','return');
 assert.equal(s.submissions['learner-01'].published.scores.reduce((a,b)=>a+b),10);
 assert.equal(s.submissions['learner-02'],undefined);
 saveAttendance(s,'2026-12-03',{'learner-01':{status:'present',note:a.session}});
}
sessions['01'].release.mode='closed';assert.equal(sessions['00'].release.mode,'all');
assert.notEqual(sessions['00'].submissions,sessions['01'].submissions);
assert.equal(sessions['16'].attendance['2026-12-03']['learner-01'].note,'16');
setLimits([3,3,2,2]);const s=seed();s.release.mode='all';submit(s,'learner-01',['a','b','c','d']);
assert.throws(()=>grade(s,'learner-01',[3,2,3,2],'Wrong rubric','return'),/outside/);
grade(s,'learner-01',[3,3,2,2],'Correct rubric','return');
console.log('PASS: all 17 assignments, distinct session records, release checks, learner separation and per-session mark limits.');
