begin;
-- Rollback-only checks for 011 (per-teacher teaching reviews, admin read-only with questions). Run after 001-011. Nothing is kept.
create function pg_temp.fails(sql text) returns boolean language plpgsql as $$
begin execute sql; return false; exception when others then return true; end $$;
create function pg_temp.as_user(uid text) returns void language sql as $$ select set_config('request.jwt.claim.sub',uid,true) $$;
create function pg_temp.check(ok boolean,what text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FAIL: %',what; end if; end $$;

insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at) values
 ('11000000-0000-4000-8000-000000000001','fc11-admin@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('11000000-0000-4000-8000-000000000002','fc11-t1@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('11000000-0000-4000-8000-000000000003','fc11-t2@example.invalid',now(),'authenticated','authenticated',now(),now()),
 ('11000000-0000-4000-8000-000000000004','fc11-l@example.invalid',now(),'authenticated','authenticated',now(),now());
insert into public.fc_members(email,name,role,active) values ('fc11-admin@example.invalid','Test admin','admin',true);
set local role authenticated;
select pg_temp.as_user('11000000-0000-4000-8000-000000000001');
do $$ begin
 perform public.fc_manage('add_teacher','{"email":"fc11-t1@example.invalid","name":"Teacher One"}');
 perform public.fc_manage('add_teacher','{"email":"fc11-t2@example.invalid","name":"Teacher Two"}');
 perform public.fc_manage('add_learner','{"email":"fc11-l@example.invalid","name":"Learner"}');
end $$;

-- Teacher One writes a review. Teacher Two writes their own for the same meeting; neither sees the other's.
select pg_temp.as_user('11000000-0000-4000-8000-000000000002');
do $$ declare s jsonb; begin
 s:=public.fc_write('05','review','{"date":"2026-12-14","review":{"start":"18:00","end":"19:00","evidence":"T1 evidence","change":"T1 change"}}',0);
 perform pg_temp.check(s->'state'->'reviews'->'2026-12-14'->>'evidence'='T1 evidence','teacher cannot see own review');
 perform pg_temp.check(s->'state'->'teamReviews'='[]','teacher sees team reviews');
end $$;
select pg_temp.as_user('11000000-0000-4000-8000-000000000003');
do $$ declare s jsonb; begin
 s:=public.fc_session('05');
 perform pg_temp.check(not (s->'state'->'reviews' ? '2026-12-14'),'teacher two sees teacher one''s review as their own');
 s:=public.fc_write('05','review','{"date":"2026-12-14","review":{"start":"18:00","end":"19:00","evidence":"T2 evidence","change":"T2 change"}}',0);
 perform pg_temp.check(s->'state'->'reviews'->'2026-12-14'->>'evidence'='T2 evidence','teacher two review not saved');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_write('05','review_note','{"date":"2026-12-14","author":"fc11-t1@example.invalid","message":"hi"}',0)$q$),'teacher wrote on another teacher''s review');
end $$;

-- The admin sees both reviews read-only and has no editable copy of them.
select pg_temp.as_user('11000000-0000-4000-8000-000000000001');
do $$ declare s jsonb; begin
 s:=public.fc_session('05');
 perform pg_temp.check(not (s->'state'->'reviews' ? '2026-12-14'),'admin form pre-filled with a teacher''s review');
 perform pg_temp.check(jsonb_array_length(s->'state'->'teamReviews')=2,'admin does not see both teachers'' reviews');
 perform pg_temp.check((select x->>'authorName' from jsonb_array_elements(s->'state'->'teamReviews') x where x->'data'->>'evidence'='T1 evidence')='Teacher One','review not labelled with teacher name');
 -- Admin saving their own review leaves the teachers' untouched.
 perform public.fc_write('05','review','{"date":"2026-12-14","review":{"start":"18:00","end":"19:00","evidence":"Admin evidence","change":"Admin change"}}',0);
 s:=public.fc_session('05');
 perform pg_temp.check((select x->'data'->>'evidence' from jsonb_array_elements(s->'state'->'teamReviews') x where x->>'author'='fc11-t1@example.invalid')='T1 evidence','admin overwrote teacher review');
 -- Admin asks Teacher One a question.
 perform public.fc_write('05','review_note','{"date":"2026-12-14","author":"fc11-t1@example.invalid","message":"Why was section 2 rushed?"}',0);
 perform pg_temp.check(pg_temp.fails($q$select public.fc_write('05','review_note','{"date":"2026-12-14","author":"fc11-t1@example.invalid","message":""}',0)$q$),'empty question accepted');
 perform pg_temp.check(jsonb_array_length(public.fc_review_inbox())=0,'admin inbox shows unanswered own question');
end $$;

-- Teacher One sees the question in their inbox and replies; Teacher Two sees nothing.
select pg_temp.as_user('11000000-0000-4000-8000-000000000003');
do $$ begin perform pg_temp.check(jsonb_array_length(public.fc_review_inbox())=0,'other teacher sees the question'); end $$;
select pg_temp.as_user('11000000-0000-4000-8000-000000000002');
do $$ declare s jsonb; begin
 perform pg_temp.check(public.fc_review_inbox()->0->'last'->>'message'='Why was section 2 rushed?','teacher inbox missing question');
 s:=public.fc_write('05','review_note','{"date":"2026-12-14","author":"fc11-t1@example.invalid","message":"Connection dropped for ten minutes."}',0);
 perform pg_temp.check(jsonb_array_length(s->'state'->'reviews'->'2026-12-14'->'thread')=2,'thread not shown to author');
 perform pg_temp.check(jsonb_array_length(public.fc_review_inbox())=0,'answered question still in teacher inbox');
 -- Editing their review keeps the conversation.
 s:=public.fc_write('05','review','{"date":"2026-12-14","review":{"start":"18:00","end":"19:10","evidence":"T1 evidence v2","change":"T1 change"}}',(s->'state'->'reviews'->'2026-12-14'->>'revision')::int);
 perform pg_temp.check(jsonb_array_length(s->'state'->'reviews'->'2026-12-14'->'thread')=2,'editing lost the thread');
end $$;
select pg_temp.as_user('11000000-0000-4000-8000-000000000001');
do $$ begin perform pg_temp.check(public.fc_review_inbox()->0->>'authorName'='Teacher One','admin inbox missing reply'); end $$;

-- Learners can't reach reviews.
select pg_temp.as_user('11000000-0000-4000-8000-000000000004');
do $$ begin
 perform pg_temp.check(pg_temp.fails('select public.fc_review_inbox()'),'learner read review inbox');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_write('05','review','{"date":"2026-12-14","review":{"start":"18:00","end":"19:00","evidence":"x","change":"x"}}',0)$q$),'learner wrote a review');
 perform pg_temp.check(not (public.fc_session('05')->'state' ? 'teamReviews'),'learner sees team reviews');
end $$;

reset role;
select 'PASS: one review per teacher, admin reads teachers'' reviews read-only with names, question and reply thread, inboxes, other teachers and learners kept out. Test data rolled back.';
rollback;
