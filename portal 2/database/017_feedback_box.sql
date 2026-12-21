-- 017: the feedback box. Learners and teachers write to the admin about the portal or the class; the admin answers, or
-- assigns the feedback to a teacher or another learner to answer.
-- Run once, after 016. It adds to the database and changes no learner, submission, mark, register or review.
-- This is separate from marking feedback, contests and questions on teaching reviews.
--
-- Who can see a piece of feedback and its replies: the person who wrote it, the admin, and whoever it is assigned to now.
-- Between learners, names stay hidden: a learner who is asked to answer is not told who wrote it, and a learner who
-- wrote it is not told which learner answered. Teachers and the admin see names.
-- Archiving a learner keeps their feedback; deleting them permanently (fc_manage 'delete_learner') removes their feedback
-- and their replies, and feedback assigned to them goes back to the admin.
--
-- fc_feedback() reads what the caller may see. fc_feedback_write(action, data) does the rest:
--   send {kind,message}, reply {id,message}, seen {asOf}; admin only: assign {id,to}, done {id}, reopen {id}.
begin;

create table if not exists public.fc_feedback_items (
 id uuid primary key default gen_random_uuid(),
 author text not null references public.fc_members(email) on update cascade on delete cascade,
 kind text check(kind in ('bug','suggestion','question')),
 message text not null check(length(message) between 1 and 2000),
 created_at timestamptz not null default now(),
 assigned_to text references public.fc_members(email) on update cascade on delete set null,
 assigned_at timestamptz, done_at timestamptz,
 author_seen_at timestamptz not null default now()
);
create table if not exists public.fc_feedback_replies (
 id bigint generated always as identity primary key,
 item uuid not null references public.fc_feedback_items(id) on delete cascade,
 author text not null references public.fc_members(email) on update cascade on delete cascade,
 message text not null check(length(message) between 1 and 2000),
 at timestamptz not null default now()
);
create index if not exists fc_feedback_items_author on public.fc_feedback_items(author,created_at desc);
create index if not exists fc_feedback_items_assigned on public.fc_feedback_items(assigned_to);
create index if not exists fc_feedback_replies_item on public.fc_feedback_replies(item,id);
alter table public.fc_feedback_items enable row level security;
alter table public.fc_feedback_replies enable row level security;
revoke all on public.fc_feedback_items,public.fc_feedback_replies from public,anon,authenticated;

-- waiting: who should act next. 'done', 'author' (answered), 'assignee' or 'admin'.
create or replace function public.fc_feedback() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member();
begin
 return jsonb_build_object('asOf',now(),'items',(
  select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'kind',i.kind,'message',i.message,'at',i.created_at,'doneAt',i.done_at,
    'mine',i.author=m.email,'assignedToMe',i.assigned_to is not distinct from m.email,
    'authorRole',a.role,'authorName',case when m.role<>'learner' or i.author=m.email then a.name end,
    'authorEmail',case when m.role='admin' then a.email end,
    'assignee',case when m.role='admin' and g.email is not null then jsonb_build_object('email',g.email,'name',g.name,'role',g.role,'active',g.active and g.dropped_at is null) end,
    'waiting',case when i.done_at is not null then 'done'
      when l.id is not null and l.author<>i.author and not (g.email is not null and i.assigned_at>l.at) then 'author'
      when g.active and g.dropped_at is null then 'assignee' else 'admin' end,
    'unread',case when i.author=m.email then (select count(*) from public.fc_feedback_replies r where r.item=i.id and r.author<>m.email and r.at>i.author_seen_at) else 0 end,
    'thread',(select coalesce(jsonb_agg(jsonb_build_object('mine',r.author=m.email,'role',w.role,'message',r.message,'at',r.at,
       'name',case when m.role='learner' and r.author<>m.email and (w.role='learner' or r.author=i.author) then null else w.name end) order by r.id),'[]')
      from public.fc_feedback_replies r join public.fc_members w on w.email=r.author where r.item=i.id)
   ) order by coalesce(l.at,i.created_at) desc,i.id),'[]')
  from public.fc_feedback_items i join public.fc_members a on a.email=i.author
  left join public.fc_members g on g.email=i.assigned_to
  left join lateral (select r.id,r.author,r.at from public.fc_feedback_replies r where r.item=i.id order by r.id desc limit 1) l on true
  where m.role='admin' or i.author=m.email or i.assigned_to=m.email));
end $$;

create or replace function public.fc_feedback_write(p_action text,p_data jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); i public.fc_feedback_items; t public.fc_members; msg text; k text; e text;
begin
 if p_data is null or jsonb_typeof(p_data)<>'object' or length(p_data::text)>20000 then raise exception 'Invalid request';end if;
 if p_action is null or p_action not in ('send','reply','seen','assign','done','reopen') then raise exception 'Unknown action';end if;
 if p_action in ('send','reply') then
  msg:=trim(coalesce(p_data->>'message',''));
  if length(msg)=0 or length(msg)>2000 then raise exception 'Write a message of up to 2,000 characters';end if;
 end if;

 if p_action='send' then
  if m.role='admin' then raise exception 'Feedback comes to you as the admin, so there is no one to send it to';end if;
  k:=nullif(p_data->>'kind','');
  if k is not null and k not in ('bug','suggestion','question') then raise exception 'Choose bug, suggestion or question, or leave it blank';end if;
  -- One at a time for each person, so the daily limit holds.
  perform 1 from public.fc_members where email=m.email for update;
  if (select count(*) from public.fc_feedback_items where author=m.email and created_at>now()-interval '1 day')>=20 then raise exception 'You have sent a lot of feedback today. Please try again tomorrow.';end if;
  insert into public.fc_feedback_items(author,kind,message) values(m.email,k,msg);
  return public.fc_feedback();
 end if;
 if p_action='seen' then
  update public.fc_feedback_items set author_seen_at=greatest(author_seen_at,least(now(),(p_data->>'asOf')::timestamptz)) where author=m.email;
  return public.fc_feedback();
 end if;

 select * into i from public.fc_feedback_items where id=(p_data->>'id')::uuid for update;
 -- The same answer whether it does not exist or belongs to someone else.
 if i.id is null or not (m.role='admin' or i.author=m.email or coalesce(i.assigned_to=m.email,false)) then raise exception 'That feedback is not available to you' using errcode='42501';end if;
 if p_action='reply' then
  if i.done_at is not null and i.author<>m.email then raise exception 'This feedback is marked as done. The admin can reopen it.';end if;
  if (select count(*) from public.fc_feedback_replies where item=i.id)>=200 then raise exception 'This conversation is full. Please send new feedback.';end if;
  insert into public.fc_feedback_replies(item,author,message,at) values(i.id,m.email,msg,clock_timestamp());
  -- Writing again on something marked as done opens it again.
  update public.fc_feedback_items set done_at=null where id=i.id and done_at is not null;
  return public.fc_feedback();
 end if;

 if m.role<>'admin' then raise exception 'Only the admin can assign or close feedback' using errcode='42501';end if;
 if p_action='assign' then
  if i.done_at is not null then raise exception 'Reopen this feedback before assigning it';end if;
  e:=lower(trim(coalesce(p_data->>'to','')));
  if e='' then
   update public.fc_feedback_items set assigned_to=null,assigned_at=null where id=i.id;
  else
   select * into t from public.fc_members where email=e;
   if t.email is null or t.role not in ('teacher','learner') or not t.active or t.dropped_at is not null then raise exception 'Choose a current teacher or learner';end if;
   if t.email=i.author then raise exception 'This person wrote the feedback. Choose someone else to answer it.';end if;
   update public.fc_feedback_items set assigned_to=t.email,assigned_at=clock_timestamp() where id=i.id and assigned_to is distinct from t.email;
  end if;
 else
  update public.fc_feedback_items set done_at=case when p_action='done' then coalesce(done_at,now()) end where id=i.id;
 end if;
 return public.fc_feedback();
end $$;

revoke all on function public.fc_feedback(),public.fc_feedback_write(text,jsonb) from public,anon,authenticated;
grant execute on function public.fc_feedback(),public.fc_feedback_write(text,jsonb) to authenticated;
commit;
