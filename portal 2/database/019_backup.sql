-- 019: backup download and putting records back (owner's suggestions list, item 4).
-- Run once, after 018. It adds to the database and changes no learner, submission, mark, register or review.
--
-- fc_backup(): every portal record as one JSON document, read in a single step so the parts agree. Admin only.
-- fc_restore(backup, apply): puts back records that are MISSING. It never changes or removes a record that exists, so
--   an old backup cannot undo newer work. With apply=false it changes nothing and only counts what is missing. Admin only.
-- Not in the backup: the uploaded course files themselves (only their list) and sign-in accounts, which are made again
--   when a person next signs in with the same email address.
-- fc_backup_log records each backup download, spreadsheet download and restore.
-- After losing the whole database: run 001-019 on a new project, sign in as the admin, then restore the file.
begin;

create table if not exists public.fc_backup_log (
 id bigint generated always as identity primary key, at timestamptz not null default now(),
 event text not null check(event in ('downloaded','spreadsheet','restored')), actor text not null, detail jsonb not null default '{}'
);
alter table public.fc_backup_log enable row level security;
revoke all on public.fc_backup_log from public,anon,authenticated;

-- Restored work brings its own trail, so it must not be logged again as if it had just been submitted.
drop trigger if exists fc_log_marking on public.fc_responses;
create trigger fc_log_marking after insert or update on public.fc_responses for each row
 when (coalesce(current_setting('fc.restoring',true),'')<>'yes') execute function fc_private.log_marking();

create or replace function public.fc_backup(p_kind text default 'downloaded') returns jsonb language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); b jsonb;
begin
 if m.role<>'admin' then raise exception 'Only the admin can download a backup' using errcode='42501';end if;
 if p_kind is null or p_kind not in ('downloaded','spreadsheet') then raise exception 'Invalid request';end if;
 select jsonb_build_object('format','dwc-portal-backup','version',1,'takenAt',now(),'tables',jsonb_build_object(
  'members',(select coalesce(jsonb_agg(to_jsonb(x) order by x.email),'[]') from public.fc_members x),
  'details',(select coalesce(jsonb_agg(to_jsonb(x) order by x.email),'[]') from public.fc_learner_details x),
  'sessions',(select coalesce(jsonb_agg(to_jsonb(x) order by x.id),'[]') from public.fc_sessions x),
  'responses',(select coalesce(jsonb_agg(to_jsonb(x) order by x.session_id,x.email),'[]') from public.fc_responses x),
  'attendance',(select coalesce(jsonb_agg(to_jsonb(x) order by x.session_id,x.meeting),'[]') from public.fc_attendance x),
  'reviews',(select coalesce(jsonb_agg(to_jsonb(x) order by x.session_id,x.meeting),'[]') from public.fc_reviews x),
  'teachingReviews',(select coalesce(jsonb_agg(to_jsonb(x) order by x.session_id,x.meeting,x.author),'[]') from public.fc_teaching_reviews x),
  'markingLog',(select coalesce(jsonb_agg(to_jsonb(x) order by x.id),'[]') from public.fc_marking_log x),
  'materials',(select coalesce(jsonb_agg(to_jsonb(x) order by x.session_id,x.path),'[]') from public.fc_materials x),
  'visits',(select coalesce(jsonb_agg(to_jsonb(x) order by x.id),'[]') from public.fc_visits x),
  'feedbackItems',(select coalesce(jsonb_agg(to_jsonb(x) order by x.created_at),'[]') from public.fc_feedback_items x),
  'feedbackReplies',(select coalesce(jsonb_agg(to_jsonb(x) order by x.id),'[]') from public.fc_feedback_replies x),
  'class',(select coalesce(jsonb_agg(to_jsonb(x)),'[]') from public.fc_class x))) into b;
 insert into public.fc_backup_log(event,actor) values(p_kind,m.email);
 return b;
end $$;

create or replace function public.fc_backup_status() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member();
begin
 if m.role<>'admin' then raise exception 'Only the admin can see backups' using errcode='42501';end if;
 return jsonb_build_object('lastDownload',(select max(at) from public.fc_backup_log where event='downloaded'));
end $$;

-- Does the work and returns the number of missing records found in each part. fc_restore undoes it when only counting.
create or replace function fc_private.put_back(t jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare n integer; c jsonb:='{}'; fresh text[]; names jsonb; k text;
begin
 foreach k in array array['members','details','sessions','responses','attendance','reviews','teachingReviews','markingLog','materials','visits','feedbackItems','feedbackReplies','class'] loop
  if jsonb_typeof(t->k) is distinct from 'array' then raise exception 'This backup file is incomplete, so nothing was changed';end if;
 end loop;
 perform 1 from public.fc_sessions order by id for update;

 with r as (select * from jsonb_populate_recordset(null::public.fc_members,t->'members')),
  i as (insert into public.fc_members(email,name,role,active,added_at,added_by,dropped_at,dropped_by,drop_reason,history)
   select email,name,role,active,added_at,added_by,dropped_at,dropped_by,drop_reason,history from r on conflict do nothing returning email,name)
 select coalesce(array_agg(email),'{}'),coalesce(jsonb_agg(name order by name),'[]') into fresh,names from i;
 update public.fc_members x set teacher=r.teacher from jsonb_populate_recordset(null::public.fc_members,t->'members') r where r.email=x.email and x.email=any(fresh) and r.teacher is not null;
 c:=c||jsonb_build_object('members',cardinality(fresh),'names',names);

 insert into public.fc_learner_details select * from jsonb_populate_recordset(null::public.fc_learner_details,t->'details') on conflict do nothing;
 get diagnostics n=row_count;c:=c||jsonb_build_object('details',n);

 insert into public.fc_sessions(id,content,release,revision,content_open) select id,content,release,revision,content_open from jsonb_populate_recordset(null::public.fc_sessions,t->'sessions') on conflict do nothing;
 get diagnostics n=row_count;c:=c||jsonb_build_object('sessions',n);
 -- A session nobody has touched since the database was set up takes its release settings from the backup.
 update public.fc_sessions s set release=r.release,revision=r.revision,content_open=r.content_open from jsonb_populate_recordset(null::public.fc_sessions,t->'sessions') r
  where r.id=s.id and s.revision=0 and not s.content_open and (r.revision>0 or r.content_open);
 get diagnostics n=row_count;c:=c||jsonb_build_object('sessions',(c->>'sessions')::int+n);

 insert into public.fc_responses(session_id,email,data,revision) select session_id,email,data,revision from jsonb_populate_recordset(null::public.fc_responses,t->'responses') on conflict do nothing;
 get diagnostics n=row_count;c:=c||jsonb_build_object('responses',n);

 -- One register holds many learners: add the learners it lacks and keep every mark already there.
 insert into public.fc_attendance as a(session_id,meeting,data,revision) select session_id,meeting,data,revision from jsonb_populate_recordset(null::public.fc_attendance,t->'attendance')
  on conflict(session_id,meeting) do update set data=excluded.data||a.data,revision=a.revision+1 where excluded.data||a.data<>a.data;
 get diagnostics n=row_count;c:=c||jsonb_build_object('attendance',n);

 insert into public.fc_reviews select * from jsonb_populate_recordset(null::public.fc_reviews,t->'reviews') on conflict do nothing;
 get diagnostics n=row_count;c:=c||jsonb_build_object('reviews',n);
 insert into public.fc_teaching_reviews select * from jsonb_populate_recordset(null::public.fc_teaching_reviews,t->'teachingReviews') on conflict do nothing;
 get diagnostics n=row_count;c:=c||jsonb_build_object('reviews',(c->>'reviews')::int+n);

 insert into public.fc_marking_log(session_id,learner,at,event,actor,actor_name,actor_role,detail)
  select r.session_id,r.learner,r.at,r.event,r.actor,r.actor_name,r.actor_role,r.detail from jsonb_populate_recordset(null::public.fc_marking_log,t->'markingLog') r
  where not exists(select 1 from public.fc_marking_log l where l.session_id=r.session_id and l.learner=r.learner and l.at=r.at and l.event=r.event) order by r.id;
 get diagnostics n=row_count;c:=c||jsonb_build_object('markingLog',n);

 -- A file's entry is only useful while the stored file is still there.
 with r as (select * from jsonb_populate_recordset(null::public.fc_materials,t->'materials') f where not exists(select 1 from public.fc_materials x where x.id=f.id or x.path=f.path)),
  i as (insert into public.fc_materials select r.* from r where exists(select 1 from storage.objects o where o.bucket_id='course-content' and o.name=r.path) returning 1)
 select (select count(*) from i),(select count(*) from r where not exists(select 1 from storage.objects o where o.bucket_id='course-content' and o.name=r.path)) into n,k;
 c:=c||jsonb_build_object('materials',n,'filesGone',k::int);

 insert into public.fc_visits(email,started_at,last_seen_at,active_seconds,signed_in)
  select r.email,r.started_at,r.last_seen_at,r.active_seconds,r.signed_in from jsonb_populate_recordset(null::public.fc_visits,t->'visits') r
  where not exists(select 1 from public.fc_visits v where v.email=r.email and v.started_at=r.started_at) order by r.id;
 get diagnostics n=row_count;c:=c||jsonb_build_object('visits',n);

 insert into public.fc_feedback_items select * from jsonb_populate_recordset(null::public.fc_feedback_items,t->'feedbackItems') on conflict do nothing;
 get diagnostics n=row_count;c:=c||jsonb_build_object('feedback',n);
 insert into public.fc_feedback_replies(item,author,message,at)
  select r.item,r.author,r.message,r.at from jsonb_populate_recordset(null::public.fc_feedback_replies,t->'feedbackReplies') r
  where not exists(select 1 from public.fc_feedback_replies x where x.item=r.item and x.author=r.author and x.at=r.at) order by r.id;
 get diagnostics n=row_count;c:=c||jsonb_build_object('feedback',(c->>'feedback')::int+n);

 insert into public.fc_class select * from jsonb_populate_recordset(null::public.fc_class,t->'class') on conflict do nothing;
 get diagnostics n=row_count;return c||jsonb_build_object('class',n);
end $$;

create or replace function public.fc_restore(p_backup jsonb,p_apply boolean default false) returns jsonb language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); c jsonb;
begin
 if m.role<>'admin' then raise exception 'Only the admin can put records back' using errcode='42501';end if;
 if p_backup is null or p_backup->>'format' is distinct from 'dwc-portal-backup' or p_backup->>'version' is distinct from '1' then raise exception 'This is not a backup file from this portal';end if;
 perform set_config('fc.restoring','yes',true);
 begin
  c:=fc_private.put_back(p_backup->'tables');
  if p_apply is not true then raise exception using errcode='FC001',message='counted';end if;
 exception when sqlstate 'FC001' then null;end;
 perform set_config('fc.restoring','',true);
 if p_apply then insert into public.fc_backup_log(event,actor,detail) values('restored',m.email,c||jsonb_build_object('takenAt',p_backup->'takenAt'));end if;
 return c||jsonb_build_object('takenAt',p_backup->'takenAt','applied',coalesce(p_apply,false));
end $$;

revoke all on all functions in schema fc_private from public,anon,authenticated;
revoke all on function public.fc_backup(text),public.fc_backup_status(),public.fc_restore(jsonb,boolean) from public,anon,authenticated;
grant execute on function public.fc_backup(text),public.fc_backup_status(),public.fc_restore(jsonb,boolean) to authenticated;
commit;
