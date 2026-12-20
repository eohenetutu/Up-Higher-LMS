begin;
create or replace function public.fc_session(p_session text) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); s public.fc_sessions; state jsonb; people jsonb; responses jsonb; att jsonb; rev jsonb; allowed boolean;
begin
 select * into s from public.fc_sessions where id=p_session; if not found then raise exception 'Unknown session';end if;
 allowed:=m.role='facilitator' or fc_private.is_open(s.release,m.email) or exists(select 1 from public.fc_responses where session_id=p_session and email=m.email and data ? 'submittedAt');
 select coalesce(jsonb_agg(jsonb_build_object('id',email,'email',email,'name',name,'active',active) order by name),'[]') into people
 from public.fc_members where (m.role='facilitator' and role='learner') or (m.role='learner' and email=m.email);
 select coalesce(jsonb_object_agg(email,
 (case when m.role='facilitator' then data else jsonb_build_object('status',data->'status','answers',data->'answers','published',data->'published','history',data->'history','submittedAt',data->'submittedAt','late',data->'late') end)
 || jsonb_build_object('revision',revision)),'{}') into responses from public.fc_responses where session_id=p_session and (m.role='facilitator' or email=m.email);
 if m.role='facilitator' then
 select coalesce(jsonb_object_agg(meeting::text,jsonb_build_object('rows',data,'revision',revision)),'{}') into att from public.fc_attendance where session_id=p_session;
 select coalesce(jsonb_object_agg(meeting::text,data||jsonb_build_object('revision',revision)),'{}') into rev from public.fc_reviews where session_id=p_session;
 end if;
 state:=jsonb_build_object('release',case when m.role='facilitator' then s.release else jsonb_build_object('mode',case when fc_private.is_open(s.release,m.email) then 'all' else 'closed' end,'selected','[]'::jsonb,'openAt',s.release->>'openAt','dueAt',s.release->>'dueAt') end,
 'revision',s.revision,'people',people,'submissions',responses,'attendance',coalesce(att,'{}'),'reviews',coalesce(rev,'{}'));
 return jsonb_build_object('assignment',case when allowed then s.content else jsonb_build_object('session',s.id,'title',s.content->>'title','questions','[]'::jsonb) end,'state',state);
end $$;

commit;
