-- 011: each teacher keeps their own teaching review; the admin reads them and can ask questions (update list item 10).
-- Run once, after 010. Existing reviews are copied, not deleted (fc_reviews is left as it was).
--
-- Why: until now there was ONE review per session and meeting date, shared by all staff. When a teacher saved it,
-- the admin opened the same editable form with the teacher's answers in it, so it looked self-written and could be overwritten.
--
-- What it changes:
--   * New table fc_teaching_reviews: one review per session, meeting date and author.
--   * Everyone (teacher or admin) writes and edits only their own review.
--   * The admin sees every teacher's review read-only, with the teacher's name, and can ask a question on it.
--     The teacher who wrote it sees the question and replies. Other teachers never see someone else's review.
--   * fc_review_inbox(): open questions for a teacher; unread replies for the admin.
--   * Existing shared reviews are copied to the staff member whose name is in the review's "by" field
--     (or to the first admin, if no staff name matches).
begin;

create table if not exists public.fc_teaching_reviews (
 session_id text references public.fc_sessions(id), meeting date not null, author text not null references public.fc_members(email),
 data jsonb not null, thread jsonb not null default '[]'::jsonb, revision integer not null default 1,
 primary key(session_id,meeting,author)
);
alter table public.fc_teaching_reviews enable row level security;
revoke all on public.fc_teaching_reviews from public,anon,authenticated;

insert into public.fc_teaching_reviews(session_id,meeting,author,data,revision)
select r.session_id,r.meeting,
 coalesce((select email from public.fc_members s where s.role in ('admin','teacher') and s.name=r.data->>'by' order by s.role='teacher' desc limit 1),
          (select email from public.fc_members s where s.role='admin' order by added_at limit 1)),
 r.data,1
from public.fc_reviews r
where exists(select 1 from public.fc_members where role='admin')
on conflict do nothing;

-- The reviews a staff member gets in the session view: their own (editable, keyed by meeting date as before),
-- and for the admin, everyone else's (read-only).
create or replace function fc_private.reviews_for(m public.fc_members,p_session text) returns jsonb language sql stable security definer set search_path='' as $$
 select jsonb_build_object(
  'mine',(select coalesce(jsonb_object_agg(meeting::text,data||jsonb_build_object('revision',revision,'thread',thread)),'{}') from public.fc_teaching_reviews where session_id=p_session and author=m.email),
  'team',case when m.role='admin' then (select coalesce(jsonb_agg(jsonb_build_object('meeting',r.meeting,'author',r.author,'authorName',a.name,'authorRole',a.role,'data',r.data,'thread',r.thread,'revision',r.revision) order by r.meeting desc,a.name),'[]')
   from public.fc_teaching_reviews r join public.fc_members a on a.email=r.author where r.session_id=p_session and r.author<>m.email) else '[]'::jsonb end)
$$;

-- fc_session (010) returns the old shared reviews; replace them with the per-teacher ones.
do $$ begin
 if to_regprocedure('fc_private.session_core(text)') is null then
  alter function public.fc_session(text) set schema fc_private;
  alter function fc_private.fc_session(text) rename to session_core;
 end if;
end $$;
create or replace function public.fc_session(p_session text) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); res jsonb:=fc_private.session_core(p_session); rv jsonb;
begin
 if fc_private.is_staff(m.role) then
  rv:=fc_private.reviews_for(m,p_session);
  res:=jsonb_set(res,'{state,reviews}',rv->'mine');
  res:=jsonb_set(res,'{state,teamReviews}',rv->'team');
 end if;
 return res;
end $$;

-- The write path (010 checks, then 008 rules) still sees 'review' last; handle reviews here before it.
do $$ begin
 if to_regprocedure('fc_private.write_010(text,text,jsonb,integer)') is null then
  alter function public.fc_write(text,text,jsonb,integer) set schema fc_private;
  alter function fc_private.fc_write(text,text,jsonb,integer) rename to write_010;
 end if;
end $$;
create or replace function public.fc_write(p_session text,p_action text,p_data jsonb,p_revision integer default 0) returns jsonb
language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); d jsonb; day date; oldrev integer; r public.fc_teaching_reviews; v_author text; msg text;
begin
 if p_action not in ('review','review_note') then return fc_private.write_010(p_session,p_action,p_data,p_revision);end if;
 if not fc_private.is_staff(m.role) then raise exception 'Teacher or admin access required' using errcode='42501';end if;
 if p_data is null or jsonb_typeof(p_data)<>'object' or length(p_data::text)>50000 then raise exception 'Invalid request';end if;
 if p_revision is null or p_revision<0 then raise exception 'Invalid revision';end if;
 if not exists(select 1 from public.fc_sessions where id=p_session) then raise exception 'Unknown session';end if;
 begin day:=(p_data->>'date')::date; exception when others then raise exception 'Choose a meeting date'; end;
 if day is null then raise exception 'Choose a meeting date';end if;
 if p_action='review' then
  -- Everyone writes only their own review.
  d:=p_data->'review';
  if jsonb_typeof(d) is distinct from 'object' or nullif(d->>'start','') is null or nullif(d->>'end','') is null or (d->>'end')::time<=(d->>'start')::time or length(trim(coalesce(d->>'evidence','')))=0 or length(trim(coalesce(d->>'change','')))=0 then raise exception 'Complete the review and check meeting times';end if;
  if (select bool_or(jsonb_typeof(value)<>'string' or length(value#>>'{}')>3000) from jsonb_each(d)) then raise exception 'Each answer can be up to 3,000 characters';end if;
  d:=(d-'revision'-'thread'-'savedAt'-'by')||jsonb_build_object('savedAt',now(),'by',m.name,'byEmail',m.email);
  select revision into oldrev from public.fc_teaching_reviews where session_id=p_session and meeting=day and author=m.email for update;
  if coalesce(oldrev,0)<>p_revision then raise exception 'Your review changed in another window. Reload before saving.';end if;
  insert into public.fc_teaching_reviews(session_id,meeting,author,data) values(p_session,day,m.email,d)
   on conflict(session_id,meeting,author) do update set data=excluded.data,revision=fc_teaching_reviews.revision+1;
 else
  -- A question from the admin, or a reply from the teacher who wrote the review.
  v_author:=lower(coalesce(p_data->>'author',''));msg:=trim(coalesce(p_data->>'message',''));
  if length(msg)=0 or length(msg)>2000 then raise exception 'Write a message of up to 2,000 characters';end if;
  select * into r from public.fc_teaching_reviews where session_id=p_session and meeting=day and author=v_author for update;
  if not found then raise exception 'That review was not found';end if;
  if m.role<>'admin' and r.author<>m.email then raise exception 'You can only reply on your own teaching review' using errcode='42501';end if;
  if m.role='admin' and r.author=m.email and jsonb_array_length(r.thread)=0 then raise exception 'There is no question to reply to on your own review';end if;
  update public.fc_teaching_reviews set thread=thread||jsonb_build_array(jsonb_build_object('by',m.email,'name',m.name,'role',m.role,'message',msg,'at',now())),revision=revision+1
   where session_id=p_session and meeting=day and author=r.author;
 end if;
 return public.fc_session(p_session);
end $$;

-- Inbox: for a teacher, their reviews whose latest message is someone else's question; for the admin, reviews whose
-- latest message is the teacher's reply (shown for 14 days).
create or replace function public.fc_review_inbox() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member();
begin
 if not fc_private.is_staff(m.role) then raise exception 'Teacher or admin access required' using errcode='42501';end if;
 return (select coalesce(jsonb_agg(jsonb_build_object('session',r.session_id,'title',s.content->>'title','meeting',r.meeting,'author',r.author,'authorName',a.name,
   'last',r.thread->-1) order by r.thread->-1->>'at' desc),'[]')
  from public.fc_teaching_reviews r join public.fc_sessions s on s.id=r.session_id join public.fc_members a on a.email=r.author
  where jsonb_array_length(r.thread)>0 and (
   (r.author=m.email and r.thread->-1->>'by'<>m.email)
   or (m.role='admin' and r.author<>m.email and r.thread->-1->>'by'=r.author and (r.thread->-1->>'at')::timestamptz>now()-interval '14 days')));
end $$;

revoke all on all functions in schema fc_private from public,anon,authenticated;
revoke all on function public.fc_session(text),public.fc_write(text,text,jsonb,integer),public.fc_review_inbox() from public,anon,authenticated;
grant execute on function public.fc_session(text),public.fc_write(text,text,jsonb,integer),public.fc_review_inbox() to authenticated;
commit;
