-- Biblioteca privada por usuário + rádio compartilhada
alter table public.tracks add column if not exists description text;
alter table public.tracks add column if not exists cover_url text;
alter table public.tracks add column if not exists cover_path text;
alter table public.tracks drop constraint if exists tracks_status_check;
alter table public.tracks add constraint tracks_status_check
  check (status in ('private','queued','playing','played','removed'));

drop policy if exists tracks_read on public.tracks;
create policy tracks_read on public.tracks for select
  using (status in ('queued','playing','played') or owner_id = auth.uid());

drop policy if exists tracks_insert_own on public.tracks;
create policy tracks_insert_own on public.tracks for insert
  with check (owner_id = auth.uid() and status in ('private','queued') and public.can_publish());

drop policy if exists tracks_admin_update on public.tracks;
drop policy if exists tracks_update on public.tracks;
create policy tracks_update on public.tracks for update
  using (
    (owner_id = auth.uid() and status in ('private','queued','played','removed'))
    or (public.is_admin() and status in ('queued','playing','played','removed'))
  )
  with check (
    (owner_id = auth.uid() and status in ('private','queued','played','removed'))
    or (public.is_admin() and status in ('queued','playing','played','removed'))
  );

drop policy if exists tracks_delete on public.tracks;
create policy tracks_delete on public.tracks for delete
  using (owner_id = auth.uid() or (public.is_admin() and status <> 'private'));
