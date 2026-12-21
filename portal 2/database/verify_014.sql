begin;
-- Rollback-only checks for 014 (course content and the attendance lock). Run after 001-014. Nothing is kept.
create function pg_temp.fails(sql text) returns boolean language plpgsql as $$
begin execute sql; return false; exception when others then return true; end $$;
create function pg_temp.as_user(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub','14000000-0000-4000-8000-00000000000'||n,true) $$;
create function pg_temp.check(ok boolean,what text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FAIL: %',what; end if; end $$;
create function pg_temp.sess(s text) returns jsonb language sql as $$ select x from jsonb_array_elements(public.fc_content()) x where x->>'session'=s $$;
create function pg_temp.objs() returns int language sql as $$ select count(*)::int from storage.objects where bucket_id='course-content' and name like '06/fc14-%' $$;
create function pg_temp.mark(day text,st text) returns void language sql as $$
 select public.fc_write('06','attendance',jsonb_build_object('date',day,'rows',jsonb_build_object('fc14-a@example.invalid',jsonb_build_object('status',st,'note',''))),
  coalesce((public.fc_session('06')->'state'->'attendance'->day->>'revision')::int,0)) $$;

insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at)
 select ('14000000-0000-4000-8000-00000000000'||n)::uuid,e,now(),'authenticated','authenticated',now(),now()
 from (values (1,'fc14-admin@example.invalid'),(2,'fc14-t@example.invalid'),(3,'fc14-a@example.invalid'),(4,'fc14-b@example.invalid'),(5,'fc14-out@example.invalid')) v(n,e);
insert into public.fc_members(email,name,role,active) values ('fc14-admin@example.invalid','Test admin','admin',true);
update public.fc_sessions set content_open=false where id='06';
set local role authenticated;
select pg_temp.as_user(1);
do $$ begin
 perform public.fc_manage('add_teacher','{"email":"fc14-t@example.invalid","name":"Teacher"}');
 perform public.fc_manage('add_learner','{"email":"fc14-a@example.invalid","name":"Ama"}');
 perform public.fc_manage('add_learner','{"email":"fc14-b@example.invalid","name":"Ben"}');
 perform public.fc_manage('assign_learner','{"email":"fc14-a@example.invalid","teacher":"fc14-t@example.invalid"}');
end $$;
insert into storage.objects(bucket_id,name,metadata) values ('course-content','06/fc14-notes.pdf','{"size":1234}'),('course-content','06/fc14-guide.docx','{"size":99}');
do $$ begin
 perform public.fc_content_write('add','{"session":"06","title":"Study notes","audience":"learners","path":"06/fc14-notes.pdf","filename":"notes.pdf"}');
 perform public.fc_content_write('add','{"session":"06","title":"Guide","audience":"staff","path":"06/fc14-guide.docx","filename":"guide.docx"}');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_content_write('add','{"session":"06","title":"X","audience":"learners","path":"06/fc14-missing.pdf","filename":"x.pdf"}')$q$),'a file that was never uploaded was listed');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_content_write('add','{"session":"07","title":"X","audience":"learners","path":"06/fc14-notes.pdf","filename":"x.pdf"}')$q$),'a file was listed under the wrong session');
end $$;

-- Closed: the learner sees neither the list nor the files. Staff see both.
select pg_temp.as_user(3);
do $$ begin
 perform pg_temp.check(pg_temp.sess('06')->>'state'='closed' and pg_temp.sess('06')->'files'='[]' and pg_temp.objs()=0,'closed content was visible to a learner');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_content_write('open','{"session":"06","open":true}')$q$),'a learner opened content');
 perform pg_temp.check(pg_temp.fails($q$insert into storage.objects(bucket_id,name) values('course-content','06/fc14-x.pdf')$q$),'a learner uploaded a file');
 perform pg_temp.check(pg_temp.fails('select * from public.fc_materials'),'the file list can be read directly');
end $$;
select pg_temp.as_user(2);
do $$ declare n int; begin
 perform pg_temp.check(jsonb_array_length(pg_temp.sess('06')->'files')>=2 and pg_temp.objs()=2,'a teacher cannot see the files');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_content_write('add','{"session":"06","title":"X","audience":"staff","path":"06/fc14-notes.pdf","filename":"x.pdf"}')$q$),'a teacher added a file');
 perform pg_temp.check(pg_temp.fails($q$insert into storage.objects(bucket_id,name) values('course-content','06/fc14-x.pdf')$q$),'a teacher uploaded a file');
 perform public.fc_content_write('open','{"session":"06","open":true}');
end $$;

-- Open, but not on the register yet: still locked. Marked present: only the learner file is visible.
select pg_temp.as_user(3);
do $$ begin
 perform pg_temp.check(pg_temp.sess('06')->>'state'='unmarked' and pg_temp.sess('06')->'files'='[]' and pg_temp.objs()=0,'content opened before the register was taken');
 perform pg_temp.as_user(2);perform pg_temp.mark('2031-01-05','present');perform pg_temp.as_user(3);
 perform pg_temp.check(pg_temp.sess('06')->>'state'='open' and not (pg_temp.sess('06')->'files') @> '[{"title":"Guide"}]' and (pg_temp.sess('06')->'files') @> '[{"title":"Study notes"}]','open content is wrong for a learner');
 perform pg_temp.check(pg_temp.objs()=1,'a learner can reach the wrong files');
end $$;
-- Every status, and a catch-up meeting. One learner's mark never changes another's access.
do $$ declare c record; begin
 for c in select * from (values ('2031-01-05','absent','absent',0),('2031-01-05','unmarked','unmarked',0),('2031-01-05','excused','open',1),('2031-01-05','late','open',1),
   ('2031-01-05','absent','absent',0),('2031-01-08','present','open',1),('2031-01-08','absent','absent',0)) v(day,st,want,n) loop
  perform pg_temp.as_user(2);perform pg_temp.mark(c.day,c.st);
  perform pg_temp.as_user(3);
  perform pg_temp.check(pg_temp.sess('06')->>'state'=c.want and pg_temp.objs()=c.n,'marked '||c.st||' on '||c.day||' should give '||c.want);
 end loop;
 perform pg_temp.check(pg_temp.sess('06')->'files'='[]','an absent learner can see file names');
 perform pg_temp.as_user(2);perform pg_temp.mark('2031-01-08','present');perform pg_temp.as_user(4);
 perform pg_temp.check(pg_temp.sess('06')->>'state'='unmarked' and pg_temp.objs()=0,'one learner''s mark opened content for another');
 perform pg_temp.as_user(1);
 perform public.fc_write('06','attendance','{"date":"2031-01-09","rows":{"fc14-b@example.invalid":{"status":"present","note":""}}}',0);
 perform pg_temp.as_user(4);perform pg_temp.check(pg_temp.objs()=1,'a present learner is locked');
end $$;
-- Someone who is not enrolled, and an archived learner, get nothing.
select pg_temp.as_user(1);
select public.fc_manage('drop_learner','{"email":"fc14-b@example.invalid","reason":"Test"}') is not null;
do $$ begin
 perform pg_temp.as_user(4);perform pg_temp.check(pg_temp.objs()=0 and pg_temp.fails('select public.fc_content()'),'an archived learner still has content');
 perform pg_temp.as_user(5);perform pg_temp.check(pg_temp.objs()=0 and pg_temp.fails('select public.fc_content()'),'an outsider has content');
end $$;
-- Removing a listing cuts learners off at once, even before the stored file is gone.
select pg_temp.as_user(1);
do $$ declare fid text; begin
 perform pg_temp.as_user(3);perform pg_temp.check(pg_temp.objs()=1,'the learner should have the file before it is removed');perform pg_temp.as_user(2);
 select x->>'id' into fid from jsonb_array_elements(pg_temp.sess('06')->'files') x where x->>'title'='Study notes' and x->>'path'='06/fc14-notes.pdf';
 perform pg_temp.check(pg_temp.fails(format($q$select public.fc_content_write('remove','{"id":"%s"}')$q$,fid)),'a teacher removed a file');
 perform pg_temp.as_user(1);perform public.fc_content_write('remove',jsonb_build_object('id',fid));
 perform pg_temp.as_user(3);perform pg_temp.check(pg_temp.objs()=0,'a removed file is still readable');
end $$;
reset role;
select 'verify_014: all checks passed' result;
rollback;
