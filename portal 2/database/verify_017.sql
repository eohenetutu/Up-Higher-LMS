begin;
-- Rollback-only checks for 017 (feedback box). Run after 001-017. Nothing is kept.
create function pg_temp.fails(sql text) returns boolean language plpgsql as $$
begin execute sql; return false; exception when others then return true; end $$;
create function pg_temp.as_user(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub','17000000-0000-4000-8000-00000000000'||n,true) $$;
create function pg_temp.check(ok boolean,what text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FAIL: %',what; end if; end $$;
-- The one item the current user can see whose message starts with p.
create function pg_temp.item(p text) returns jsonb language sql as $$ select x from jsonb_array_elements(public.fc_feedback()->'items') x where x->>'message' like p||'%' $$;
create function pg_temp.act(a text,p text,extra jsonb default '{}') returns void language sql as $$ select public.fc_feedback_write(a,jsonb_build_object('id',current_setting('fc17.'||p))||extra) $$;

insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at)
 select ('17000000-0000-4000-8000-00000000000'||n)::uuid,e,now(),'authenticated','authenticated',now(),now()
 from (values (1,'fc17-admin@example.invalid'),(2,'fc17-t@example.invalid'),(3,'fc17-a@example.invalid'),(4,'fc17-b@example.invalid'),(5,'fc17-c@example.invalid'),(6,'fc17-out@example.invalid')) v(n,e);
insert into public.fc_members(email,name,role,active) values ('fc17-admin@example.invalid','Test admin','admin',true);
set local role authenticated;
select pg_temp.as_user(1);
do $$ begin
 perform public.fc_manage('add_teacher','{"email":"fc17-t@example.invalid","name":"Teacher Tee"}');
 perform public.fc_manage('add_learner','{"email":"fc17-a@example.invalid","name":"Ama"}');
 perform public.fc_manage('add_learner','{"email":"fc17-b@example.invalid","name":"Ben"}');
 perform public.fc_manage('add_learner','{"email":"fc17-c@example.invalid","name":"Cee"}');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_feedback_write('send','{"message":"x"}')$q$),'the admin sent feedback to themselves');
end $$;

select pg_temp.as_user(3);
do $$ begin
 perform public.fc_feedback_write('send','{"message":"AMA one","kind":"bug"}');
 perform public.fc_feedback_write('send','{"message":"AMA two"}');
 perform set_config('fc17.one',pg_temp.item('AMA one')->>'id',true);
 perform set_config('fc17.two',pg_temp.item('AMA two')->>'id',true);
 perform pg_temp.check(pg_temp.item('AMA one')->>'waiting'='admin' and (pg_temp.item('AMA one')->>'mine')::boolean and pg_temp.item('AMA two')->'kind'='null','sent feedback wrong');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_feedback_write('send','{"message":"  "}')$q$) and pg_temp.fails($q$select public.fc_feedback_write('send','{"message":"x","kind":"rude"}')$q$) and pg_temp.fails($q$select public.fc_feedback_write('send',jsonb_build_object('message',repeat('x',2001)))$q$) and pg_temp.fails($q$select public.fc_feedback_write('burn','{}')$q$) and pg_temp.fails($q$select public.fc_feedback_write(null,'{}')$q$),'bad input accepted');
 perform pg_temp.check(pg_temp.fails($q$select pg_temp.act('assign','one','{"to":"fc17-b@example.invalid"}')$q$) and pg_temp.fails($q$select pg_temp.act('done','one')$q$),'a learner assigned or closed feedback');
 perform pg_temp.check(pg_temp.fails('select * from public.fc_feedback_items') and pg_temp.fails('select * from public.fc_feedback_replies'),'the tables can be reached directly');
end $$;
-- Nobody else sees it until it is assigned to them.
select pg_temp.as_user(2);
do $$ begin
 perform pg_temp.check(jsonb_array_length(public.fc_feedback()->'items')=0 and pg_temp.fails($q$select pg_temp.act('reply','one','{"message":"hi"}')$q$),'a teacher reached unassigned feedback');
 perform public.fc_feedback_write('send','{"message":"TEE one","kind":"suggestion"}');
 perform set_config('fc17.tee',pg_temp.item('TEE one')->>'id',true);
end $$;
select pg_temp.as_user(4);
do $$ begin perform pg_temp.check(jsonb_array_length(public.fc_feedback()->'items')=0 and pg_temp.fails($q$select pg_temp.act('reply','one','{"message":"hi"}')$q$),'a learner reached another learner''s feedback'); end $$;

-- The admin sees everything with names, replies to one and assigns the others.
select pg_temp.as_user(1);
do $$ begin
 perform pg_temp.check(pg_temp.item('AMA one')->>'authorName'='Ama' and pg_temp.item('TEE one')->>'authorName'='Teacher Tee','admin view wrong');
 perform pg_temp.act('reply','two','{"message":"Thank you"}');
 perform pg_temp.check(pg_temp.item('AMA two')->>'waiting'='author','an answered item is still waiting');
 perform pg_temp.check(pg_temp.fails($q$select pg_temp.act('assign','one','{"to":"fc17-a@example.invalid"}')$q$) and pg_temp.fails($q$select pg_temp.act('assign','one','{"to":"fc17-out@example.invalid"}')$q$),'assigned to the author or an outsider');
 perform pg_temp.act('assign','one','{"to":"fc17-b@example.invalid"}');
 perform pg_temp.act('assign','two','{"to":"fc17-t@example.invalid"}');
 perform pg_temp.act('assign','tee','{"to":"fc17-b@example.invalid"}');
 perform pg_temp.check(pg_temp.item('AMA one')->>'waiting'='assignee' and pg_temp.item('AMA two')->>'waiting'='assignee' and pg_temp.item('AMA one')->'assignee'->>'name'='Ben','assignment wrong');
end $$;

-- The assigned learner answers without being told who wrote it.
select pg_temp.as_user(4);
do $$ declare f jsonb:=public.fc_feedback(); begin
 perform pg_temp.check(jsonb_array_length(f->'items')=2 and (pg_temp.item('AMA one')->>'assignedToMe')::boolean and pg_temp.item('AMA one')->'authorName'='null' and pg_temp.item('TEE one')->'authorName'='null','assigned learner view wrong');
 perform pg_temp.check(f::text not like '%Ama%' and f::text not like '%Teacher Tee%' and f::text not like '%@%','a learner was told who wrote the feedback');
 perform pg_temp.act('reply','one','{"message":"Try another browser"}');
 perform pg_temp.act('reply','tee','{"message":"Good idea"}');
 perform pg_temp.check((pg_temp.item('AMA one')->>'unread')::int=0,'the person answering has unread replies');
end $$;
select pg_temp.as_user(3);
do $$ declare f jsonb:=public.fc_feedback(); begin
 perform pg_temp.check((pg_temp.item('AMA one')->>'unread')::int=1 and pg_temp.item('AMA one')->>'waiting'='author' and pg_temp.item('AMA one')->'assignee'='null','author view wrong');
 perform pg_temp.check(f::text not like '%Ben%' and f::text not like '%@%' and pg_temp.item('AMA one')->'thread'->0->>'role'='learner','the author was told which learner answered');
 perform pg_temp.check(pg_temp.item('AMA two')->'thread'->0->>'name'='Test admin','the admin''s name is missing');
 perform public.fc_feedback_write('seen',jsonb_build_object('asOf',clock_timestamp()+interval '1 day'));
 perform pg_temp.act('reply','one','{"message":"Still broken"}');
 perform pg_temp.check(pg_temp.item('AMA one')->>'waiting'='assignee','a follow-up did not go back to the assignee');
end $$;
-- The assigned learner still sees no name on the author's follow-up.
select pg_temp.as_user(4);
do $$ begin perform pg_temp.check(public.fc_feedback()::text not like '%Ama%' and pg_temp.item('AMA one')->'thread'->1->'name'='null','a follow-up named the author'); end $$;
-- Teachers see names, both on feedback assigned to them and on answers to their own.
select pg_temp.as_user(2);
do $$ begin
 perform pg_temp.check(pg_temp.item('AMA two')->>'authorName'='Ama' and pg_temp.item('TEE one')->'thread'->0->>'name'='Ben' and pg_temp.item('AMA one') is null and public.fc_feedback()::text not like '%@%','teacher view wrong');
 perform pg_temp.act('reply','two','{"message":"From teacher"}');
end $$;

-- Taking it back, closing and reopening.
select pg_temp.as_user(1);
do $$ begin perform pg_temp.act('assign','one','{"to":""}'); perform pg_temp.act('done','two'); perform pg_temp.check(pg_temp.item('AMA one')->>'waiting'='admin' and pg_temp.item('AMA two')->>'waiting'='done','unassign or done wrong'); end $$;
select pg_temp.as_user(4);
do $$ begin perform pg_temp.check(pg_temp.item('AMA one') is null and pg_temp.fails($q$select pg_temp.act('reply','one','{"message":"x"}')$q$),'access stayed after it was taken back'); end $$;
select pg_temp.as_user(2);
do $$ begin perform pg_temp.check(pg_temp.fails($q$select pg_temp.act('reply','two','{"message":"x"}')$q$),'answered something marked as done'); end $$;
select pg_temp.as_user(3);
do $$ begin
 perform pg_temp.act('reply','two','{"message":"One more thing"}');
 perform pg_temp.check(pg_temp.item('AMA two')->>'waiting'='assignee','writing again did not reopen it');
 for n in 1..18 loop perform public.fc_feedback_write('send',jsonb_build_object('message','many '||n)); end loop;
 perform pg_temp.check(pg_temp.fails($q$select public.fc_feedback_write('send','{"message":"too many"}')$q$),'no daily limit');
end $$;

-- An archived assignee: back to the admin. A deleted learner: their feedback and replies go.
select pg_temp.as_user(1);
do $$ begin
 perform pg_temp.act('assign','one','{"to":"fc17-c@example.invalid"}');
 perform public.fc_manage('drop_learner','{"email":"fc17-c@example.invalid","reason":"Moved"}');
 perform pg_temp.check(pg_temp.item('AMA one')->>'waiting'='admin' and not (pg_temp.item('AMA one')->'assignee'->>'active')::boolean,'feedback is stuck with an archived learner');
 perform pg_temp.check(pg_temp.fails($q$select pg_temp.act('assign','two','{"to":"fc17-c@example.invalid"}')$q$),'assigned to an archived learner');
 perform public.fc_manage('delete_learner','{"email":"fc17-c@example.invalid","confirm":"fc17-c@example.invalid"}');
 perform pg_temp.check(pg_temp.item('AMA one')->'assignee'='null','a deleted learner is still assigned');
 perform public.fc_manage('delete_learner','{"email":"fc17-b@example.invalid","confirm":"fc17-b@example.invalid"}');
 perform pg_temp.check(jsonb_array_length(pg_temp.item('TEE one')->'thread')=0,'a deleted learner''s reply stayed');
 perform public.fc_manage('delete_learner','{"email":"fc17-a@example.invalid","confirm":"fc17-a@example.invalid"}');
 perform pg_temp.check(pg_temp.item('AMA') is null and pg_temp.item('many') is null,'a deleted learner''s feedback stayed');
end $$;
select pg_temp.as_user(6);
do $$ begin perform pg_temp.check(pg_temp.fails('select public.fc_feedback()') and pg_temp.fails($q$select public.fc_feedback_write('send','{"message":"x"}')$q$),'an unenrolled user got in'); end $$;
set local role anon;
do $$ begin perform pg_temp.check(pg_temp.fails('select public.fc_feedback()') and pg_temp.fails($q$select public.fc_feedback_write('send','{"message":"x"}')$q$),'anonymous access'); end $$;
select 'PASS: feedback reaches the admin, who can answer or assign it; only the people involved see it, and learners never see each other''s names. Test data rolled back.';
rollback;
