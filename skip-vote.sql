-- =====================================================================
-- Resonance Core Rádio BR — VOTAÇÃO DE SKIP (regras do Rafa, aprovadas
-- pelo Marcos em 11/12/2026)
-- Cole inteiro no Supabase > SQL Editor > Run. Idempotente: pode rodar
-- de novo sem duplicar nada. NÃO apaga dados existentes.
--
-- Regras implementadas NO SERVIDOR (decisão nunca é do cliente):
--   * só usuário LOGADO vota;
--   * 1 voto por pessoa por faixa (PK composta);
--   * pula com MÍNIMO de 3 votos E pelo menos 60% dos ouvintes
--     logados presentes (heartbeat recente);
--   * com 1–2 ouvintes presentes NÃO pula por votação;
--   * ADM continua pulando na hora pelo caminho que já existe
--     (este SQL não mexe no skip do ADM);
--   * cooldown de 30s entre pulos POR VOTAÇÃO;
--   * anti pulo duplo: a linha do radio_state é travada
--     (SELECT ... FOR UPDATE) durante a decisão — dois votos
--     simultâneos nunca avançam duas faixas.
--
-- O avanço NÃO chama advance_radio(): aquela função só avança quando
-- a faixa já acabou (é a do cron de 1 min). Aqui o avanço é imediato
-- e segue a mesma ordem do front: prioridade Pix vencida
-- (priority_boosts, se existir) > fila escolhida (queued, ordem de
-- entrada) > replay das já tocadas (played, sorteio, sem repetir a
-- atual). Biblioteca privada não é tocada: faixa 'private' nunca
-- entra como próxima.
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- 1) Votos: 1 por pessoa por faixa
-- ---------------------------------------------------------------------
create table if not exists public.skip_votes (
  track_id   uuid not null references public.tracks(id) on delete cascade,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (track_id, user_id)
);
create index if not exists skip_votes_track_idx on public.skip_votes(track_id);

-- ---------------------------------------------------------------------
-- 2) Presença de ouvinte logado (heartbeat) — é assim que o servidor
--    conta quantos estão presentes para o cálculo dos 60%.
--    O front chama heartbeat_listener() a cada ~15s enquanto ouve.
-- ---------------------------------------------------------------------
create table if not exists public.listener_presence (
  user_id      uuid primary key references public.profiles(id) on delete cascade,
  listening    boolean not null default true,
  last_seen_at timestamptz not null default now()
);
create index if not exists listener_presence_seen_idx
  on public.listener_presence(last_seen_at) where listening;

-- ---------------------------------------------------------------------
-- 3) Cooldown do pulo por votação fica no próprio radio_state
-- ---------------------------------------------------------------------
alter table public.radio_state
  add column if not exists last_vote_skip_at timestamptz;

-- ---------------------------------------------------------------------
-- 4) RLS
--    skip_votes: leitura pública (contador ao vivo + realtime);
--    inserção direta só do próprio voto logado (o caminho normal é
--    a função vote_to_skip, security definer). Sem update/delete
--    pelo cliente.
--    listener_presence: cada um só enxerga/mexe na própria linha;
--    a contagem de presentes sai pelas funções security definer.
-- ---------------------------------------------------------------------
alter table public.skip_votes enable row level security;
alter table public.listener_presence enable row level security;

drop policy if exists skip_votes_read on public.skip_votes;
create policy skip_votes_read on public.skip_votes
  for select using (true);

drop policy if exists skip_votes_insert_own on public.skip_votes;
create policy skip_votes_insert_own on public.skip_votes
  for insert with check (user_id = auth.uid());

drop policy if exists listener_presence_own on public.listener_presence;
create policy listener_presence_own on public.listener_presence
  for all using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Realtime nos votos: o contador sobe na tela de todo mundo sem polling.
do $$ begin
  alter publication supabase_realtime add table public.skip_votes;
exception when duplicate_object then null; end $$;

-- ---------------------------------------------------------------------
-- 5) Heartbeat: o front chama enquanto o usuário logado está ouvindo.
--    p_listening=false ao pausar/sair (some da contagem de presentes).
-- ---------------------------------------------------------------------
create or replace function public.heartbeat_listener(p_listening boolean default true)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    return; -- visitante não entra na contagem (só logado vota/conta)
  end if;
  insert into public.listener_presence(user_id, listening, last_seen_at)
  values (auth.uid(), coalesce(p_listening, true), now())
  on conflict (user_id) do update
    set listening = excluded.listening,
        last_seen_at = now();
end $$;

-- ---------------------------------------------------------------------
-- 6) Contagem atual (para o front mostrar "X de Y necessários").
--    Pode ser chamada por visitante (só leitura de números).
--    Presente = logado, ouvindo, heartbeat nos últimos 45s.
--    Voto só conta se quem votou ainda está presente.
-- ---------------------------------------------------------------------
create or replace function public.skip_vote_status()
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_track   uuid;
  v_is_on   boolean;
  v_present int;
  v_votes   int;
  v_needed  int;
  v_mine    boolean := false;
  v_cool    int := 0;
  v_last    timestamptz;
begin
  select current_track_id, is_on, last_vote_skip_at
    into v_track, v_is_on, v_last
    from public.radio_state where id = 1;

  select count(*) into v_present
    from public.listener_presence
   where listening and last_seen_at > now() - interval '45 seconds';

  if v_track is null then
    v_votes := 0;
  else
    select count(*) into v_votes
      from public.skip_votes sv
      join public.listener_presence lp
        on lp.user_id = sv.user_id
       and lp.listening
       and lp.last_seen_at > now() - interval '45 seconds'
     where sv.track_id = v_track;

    if auth.uid() is not null then
      select exists(select 1 from public.skip_votes
                     where track_id = v_track and user_id = auth.uid())
        into v_mine;
    end if;
  end if;

  v_needed := greatest(3, ceil(0.6 * v_present)::int);

  if v_last is not null then
    v_cool := greatest(0, 30 - floor(extract(epoch from (now() - v_last)))::int);
  end if;

  return jsonb_build_object(
    'track_id', v_track,
    'is_on', coalesce(v_is_on, false),
    'present', v_present,
    'votes', v_votes,
    'needed', v_needed,
    'already_voted', v_mine,
    'cooldown_remaining', v_cool,
    'can_skip_by_vote', (v_present >= 3 and v_votes >= v_needed and v_cool = 0)
  );
end $$;

-- ---------------------------------------------------------------------
-- 7) Próxima faixa (mesma ordem do front). Interna, sem grant público.
-- ---------------------------------------------------------------------
create or replace function public.radio_next_track_id(p_exclude uuid)
returns uuid
language plpgsql stable security definer set search_path = public as $$
declare
  v_next uuid;
begin
  -- 7a) Prioridade Pix vencida, se a tabela/colunas existirem neste banco.
  if to_regclass('public.priority_boosts') is not null
     and exists (select 1 from information_schema.columns
                  where table_schema = 'public'
                    and table_name = 'priority_boosts'
                    and column_name = 'next_at') then
    begin
      execute $q$
        select b.track_id
          from public.priority_boosts b
          join public.tracks t on t.id = b.track_id
         where b.status = 'active'
           and (b.next_at is null or b.next_at <= now() + interval '2 seconds')
           and t.status in ('queued', 'played')
           and ($1 is null or t.id <> $1)
         order by b.next_at nulls first
         limit 1
      $q$ into v_next using p_exclude;
    exception when others then
      v_next := null; -- boost é best-effort: nunca trava o pulo
    end;
    if v_next is not null then
      return v_next;
    end if;
  end if;

  -- 7b) Fila escolhida: ordem de entrada (created_at, desempate por id).
  select id into v_next
    from public.tracks
   where status = 'queued'
     and (p_exclude is null or id <> p_exclude)
   order by created_at asc, id asc
   limit 1;
  if v_next is not null then
    return v_next;
  end if;

  -- 7c) Replay: sorteio entre as já tocadas, sem repetir a atual.
  select id into v_next
    from public.tracks
   where status = 'played'
     and (p_exclude is null or id <> p_exclude)
   order by random()
   limit 1;

  return v_next; -- pode ser null se não houver nada além da atual
end $$;

-- ---------------------------------------------------------------------
-- 8) Votar para pular — a decisão é TODA aqui, no servidor.
--    Retorna jsonb: { ok, skipped, reason, votes, needed, present,
--                     already_voted, cooldown_remaining, track_id }
--    reason: 'skipped' | 'counted' | 'not_logged_in' | 'radio_off' |
--            'no_track' | 'cooldown' | 'not_enough_present'
-- ---------------------------------------------------------------------
create or replace function public.vote_to_skip()
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_uid     uuid := auth.uid();
  v_track   uuid;
  v_is_on   boolean;
  v_last    timestamptz;
  v_present int;
  v_votes   int;
  v_needed  int;
  v_mine    boolean := false;
  v_cool    int := 0;
  v_next    uuid;
  v_status  text;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'skipped', false,
                              'reason', 'not_logged_in');
  end if;

  -- Quem vota está presente: renova o próprio heartbeat.
  perform public.heartbeat_listener(true);

  -- Trava o estado da rádio: serializa votos simultâneos e impede
  -- pulo duplo (o segundo voto já enxerga a faixa nova).
  select current_track_id, is_on, last_vote_skip_at
    into v_track, v_is_on, v_last
    from public.radio_state where id = 1
    for update;

  if not coalesce(v_is_on, false) then
    return jsonb_build_object('ok', false, 'skipped', false,
                              'reason', 'radio_off');
  end if;
  if v_track is null then
    return jsonb_build_object('ok', false, 'skipped', false,
                              'reason', 'no_track');
  end if;

  -- Registra o voto (1 por pessoa por faixa; repetir não duplica).
  insert into public.skip_votes(track_id, user_id)
  values (v_track, v_uid)
  on conflict (track_id, user_id) do nothing;
  v_mine := true;

  -- Limpeza leve: voto velho de faixa que já saiu do ar não acumula.
  delete from public.skip_votes
   where created_at < now() - interval '1 day';

  select count(*) into v_present
    from public.listener_presence
   where listening and last_seen_at > now() - interval '45 seconds';

  select count(*) into v_votes
    from public.skip_votes sv
    join public.listener_presence lp
      on lp.user_id = sv.user_id
     and lp.listening
     and lp.last_seen_at > now() - interval '45 seconds'
   where sv.track_id = v_track;

  v_needed := greatest(3, ceil(0.6 * v_present)::int);

  if v_last is not null then
    v_cool := greatest(0, 30 - floor(extract(epoch from (now() - v_last)))::int);
  end if;

  -- Com 1–2 presentes não pula (o mínimo de 3 já barra, mas a regra
  -- fica explícita e o front recebe o motivo certo).
  if v_present < 3 then
    return jsonb_build_object('ok', true, 'skipped', false,
      'reason', 'not_enough_present', 'votes', v_votes,
      'needed', v_needed, 'present', v_present,
      'already_voted', v_mine, 'cooldown_remaining', v_cool,
      'track_id', v_track);
  end if;

  if v_votes < v_needed then
    return jsonb_build_object('ok', true, 'skipped', false,
      'reason', 'counted', 'votes', v_votes,
      'needed', v_needed, 'present', v_present,
      'already_voted', v_mine, 'cooldown_remaining', v_cool,
      'track_id', v_track);
  end if;

  if v_cool > 0 then
    return jsonb_build_object('ok', true, 'skipped', false,
      'reason', 'cooldown', 'votes', v_votes,
      'needed', v_needed, 'present', v_present,
      'already_voted', v_mine, 'cooldown_remaining', v_cool,
      'track_id', v_track);
  end if;

  -- Critério atingido: avança UMA vez, aqui dentro da trava.
  v_next := public.radio_next_track_id(v_track);

  select status into v_status from public.tracks where id = v_track;
  if v_status not in ('removed', 'blocked', 'private') then
    update public.tracks set status = 'played' where id = v_track;
  end if;

  if v_next is not null then
    update public.tracks set status = 'playing' where id = v_next;
  end if;

  update public.radio_state
     set current_track_id = v_next,
         started_at = case when v_next is null then null else now() end,
         is_on = true,
         updated_at = now(),
         last_vote_skip_at = now()
   where id = 1;

  -- Votos da faixa pulada não vazam pra próxima.
  delete from public.skip_votes where track_id = v_track;

  return jsonb_build_object('ok', true, 'skipped', true,
    'reason', 'skipped', 'votes', v_votes,
    'needed', v_needed, 'present', v_present,
    'already_voted', v_mine, 'cooldown_remaining', 30,
    'track_id', v_next);
end $$;

-- ---------------------------------------------------------------------
-- 9) Permissões de execução
--    vote_to_skip e heartbeat: só logado. status: visitante também
--    pode ver o contador. radio_next_track_id: ninguém pelo cliente.
-- ---------------------------------------------------------------------
revoke all on function public.radio_next_track_id(uuid) from public;
revoke all on function public.vote_to_skip() from public;
revoke all on function public.heartbeat_listener(boolean) from public;
revoke all on function public.skip_vote_status() from public;

grant execute on function public.vote_to_skip() to authenticated;
grant execute on function public.heartbeat_listener(boolean) to authenticated;
grant execute on function public.skip_vote_status() to anon, authenticated;

-- =====================================================================
-- Fim. Depois de rodar: o front chama heartbeat_listener a cada ~15s
-- (logado e ouvindo), skip_vote_status pro contador e vote_to_skip
-- no botão "Votar para pular". O skip do ADM não muda.
-- =====================================================================
