import { getApiBase, getSupabaseAnonKey } from './config';

let getAccessToken: () => Promise<string | null> = async () => null;
let onUnauthorized: (() => void) | null = null;

export function setAccessTokenGetter(fn: () => Promise<string | null>) {
  getAccessToken = fn;
}

/** Register a callback invoked when the server returns 401 (expired/invalid JWT). */
export function setOnUnauthorized(fn: () => void) {
  onUnauthorized = fn;
}

/** Expose the stored token getter for direct REST calls. */
export function getStoredAccessToken(): Promise<string | null> {
  return getAccessToken();
}

export class ApiError extends Error {
  constructor(
    public status: number,
    message: string,
    public path?: string
  ) {
    super(message);
    this.name = 'ApiError';
  }
}

export async function apiFetch<T>(path: string, options: RequestInit = {}): Promise<T> {
  const base = getApiBase();
  if (!base) {
    throw new ApiError(0, 'Set EXPO_PUBLIC_LATE_ADD_API_URL or EXPO_PUBLIC_SUPABASE_URL in .env');
  }
  const token = await getAccessToken();
  if (!token) {
    throw new ApiError(401, 'Sign in first');
  }
  const url = path.startsWith('http') ? path : `${base}${path.startsWith('/') ? '' : '/'}${path}`;
  const headers: Record<string, string> = {
    'Content-Type': 'application/json',
    ...(options.headers as Record<string, string>),
  };
  headers.Authorization = `Bearer ${token}`;
  const res = await fetch(url, { ...options, headers });
  const text = await res.text();
  if (!res.ok) {
    let msg = text;
    try {
      const j = JSON.parse(text) as { error?: string };
      if (j?.error) msg = j.error;
    } catch {
      /* keep text */
    }
    if (res.status === 401 && onUnauthorized) {
      onUnauthorized();
    }
    throw new ApiError(res.status, msg, path);
  }
  if (!text) return undefined as T;
  return JSON.parse(text) as T;
}

export type Group = {
  id: string;
  name: string;
  section_id?: string | null;
  logo_url?: string | null;
  dollars_per_point?: number | null;
  /** 'league' = a playing group (player-visible); 'roster' = a prospect pool
   *  (hidden from players, browsable by super-admins). Migration 052. Defaults
   *  to 'league' when absent so a pre-052 API response never reads as a roster. */
  group_type: 'league' | 'roster';
};
export type Section = { id: string; name: string };

export type Season = {
  id: string;
  group_id: string;
  name: string | null;
  start_date: string;
  end_date: string;
  /** Manually-recorded Cup Champion (migration 025). NULL on current/future/legacy seasons. */
  cup_champion_player_id?: string | null;
  /** Optional free-text note explaining how the champion was decided (migration 025). */
  cup_champion_notes?: string | null;
  /** UI-only playoff-era flag (migration 050). Present on bootstrap seasons. */
  playoff_format?: boolean;
  /** Set when the season's standings are frozen into season_standings_final
   *  (migration 058). Absent on a pre-058 /seasons response — treat as open. */
  closed_at?: string | null;
};

export async function listGroups(): Promise<Group[]> {
  try {
    const data = await apiFetch<{ groups?: Group[] }>('/groups');
    // Defensive: an old /groups deploy (pre-052) omits group_type — treat a
    // missing value as 'league' so nothing is accidentally hidden as a roster.
    return (data.groups ?? []).map((g) => ({ ...g, group_type: g.group_type ?? 'league' }));
  } catch (e) {
    if (e instanceof ApiError && e.status === 404) return [];
    throw e;
  }
}

export async function listSections(): Promise<Section[]> {
  const base = getApiBase().replace(/\/functions\/v1\/?$/, '');
  const token = await getAccessToken();
  if (!base || !token) return [];
  try {
    const anonKey = getSupabaseAnonKey();
    const res = await fetch(`${base}/rest/v1/sections?select=id,name&order=name`, {
      headers: {
        Authorization: `Bearer ${token}`,
        apikey: anonKey || token,
      },
    });
    if (!res.ok) return [];
    return (await res.json()) as Section[];
  } catch {
    return [];
  }
}

export async function getActiveMemberCount(groupId: string): Promise<number> {
  const base = getApiBase().replace(/\/functions\/v1\/?$/, '');
  const token = await getAccessToken();
  if (!base || !token) return 0;
  try {
    const anonKey = getSupabaseAnonKey();
    const reqHeaders = { Authorization: `Bearer ${token}`, apikey: anonKey || token };
    const memRes = await fetch(
      `${base}/rest/v1/group_members?group_id=eq.${encodeURIComponent(groupId)}&is_active=eq.1&select=player_id`,
      { headers: reqHeaders }
    );
    if (!memRes.ok) return 0;
    const mem = (await memRes.json()) as { player_id: string }[];
    if (!Array.isArray(mem) || mem.length === 0) return 0;
    // Retirement lives on players.retired_at; group_members has no FK to
    // players so we can't embed-filter it — resolve in a second query and
    // count only non-retired active members.
    const ids = [...new Set(mem.map((m) => m.player_id))];
    const inList = ids.map((id) => `"${id}"`).join(',');
    const res = await fetch(
      `${base}/rest/v1/players?id=in.(${inList})&retired_at=is.null&select=id`,
      { headers: { ...reqHeaders, Prefer: 'count=exact' } }
    );
    if (!res.ok) return 0;
    const count = res.headers.get('content-range');
    if (count) {
      const match = count.match(/\/(\d+)/);
      if (match) return parseInt(match[1], 10);
    }
    const data = await res.json();
    return Array.isArray(data) ? data.length : 0;
  } catch {
    return 0;
  }
}

export type GroupMember = {
  id: string;
  group_id: string;
  player_id: string;
  role: string;
  is_active: number;
};

export type PlayerDetail = {
  id: string;
  display_name: string;
  full_name: string | null;
  email: string | null;
  venmo_handle: string | null;
  is_active: number;
  /** Non-null = player retired/resigned (migration 029). Operational pickers hide these. */
  retired_at: string | null;
};

export type MemberWithPlayer = GroupMember & { player: PlayerDetail };

export async function listGroupMembers(groupId: string): Promise<MemberWithPlayer[]> {
  const base = getApiBase().replace(/\/functions\/v1\/?$/, '');
  const token = await getAccessToken();
  if (!base || !token) return [];
  const anonKey = getSupabaseAnonKey();
  const headers = { Authorization: `Bearer ${token}`, apikey: anonKey || token };
  try {
    const [membersRes, playersRes] = await Promise.all([
      fetch(`${base}/rest/v1/group_members?group_id=eq.${encodeURIComponent(groupId)}&select=id,group_id,player_id,role,is_active`, { headers }),
      fetch(`${base}/rest/v1/players?select=id,display_name,full_name,email,venmo_handle,is_active,retired_at`, { headers }),
    ]);
    if (!membersRes.ok || !playersRes.ok) return [];
    const members: GroupMember[] = await membersRes.json();
    const players: PlayerDetail[] = await playersRes.json();
    const playerMap = new Map(players.map((p) => [p.id, p]));
    return members
      .map((m) => {
        const p = playerMap.get(m.player_id);
        if (!p) return null;
        return { ...m, player: p };
      })
      .filter((x): x is MemberWithPlayer => x !== null)
      .sort((a, b) => a.player.display_name.localeCompare(b.player.display_name));
  } catch {
    return [];
  }
}

/**
 * PATCH a players row by id, authenticated as the current user (the access
 * token from AuthContext). Authorization is enforced by RLS (`players_update`,
 * migration 015): the owning auth user can update their own row, a super admin
 * can update any row.
 *
 * The previous `&user_id=eq.<userId>` URL filter was redundant with RLS and
 * actively harmful: callers had to re-derive the user_id (group-members.tsx
 * scraped it out of storage under the wrong key), and when that produced an
 * empty/incorrect value the filter matched ZERO rows. PostgREST then returns
 * 2xx for a no-op update, so the UI reported "Saved" while nothing persisted —
 * a silent self-edit failure. Drop the filter and let RLS do the gating (this
 * mirrors the same fix already applied to windex-admin's updatePlayer).
 *
 * Returns true only when at least one row was actually updated, so a no-op can
 * never be mistaken for a successful save.
 */
export async function updatePlayerRest(playerId: string, updates: Record<string, unknown>): Promise<boolean> {
  const base = getApiBase().replace(/\/functions\/v1\/?$/, '');
  const token = await getAccessToken();
  if (!base || !token) return false;
  const anonKey = getSupabaseAnonKey();
  const res = await fetch(
    `${base}/rest/v1/players?id=eq.${encodeURIComponent(playerId)}`,
    {
      method: 'PATCH',
      // return=representation so we can confirm a row actually changed.
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}`, apikey: anonKey || token, Prefer: 'return=representation' },
      body: JSON.stringify({ ...updates, updated_at: new Date().toISOString() }),
    }
  );
  if (!res.ok) return false;
  const rows = await res.json().catch(() => []);
  return Array.isArray(rows) && rows.length > 0;
}

/**
 * PATCH a group_members row by id, authenticated as the current user. Like
 * updatePlayerRest, authorization is RLS: `group_members_update` (migration
 * 015) allows a super admin or the group's admin to update the row.
 *
 * Hardened against the silent-0-row landmine (was `return=minimal` + `res.ok`,
 * so an RLS-filtered / id-not-found PATCH returned 2xx and read as a save that
 * never happened). Now `return=representation` + a ≥1-row assertion, throwing
 * on failure — matching windex-admin's updateMembership and playerInvite.ts's
 * membership writes. NOTE: body carries NO updated_at — group_members has no
 * such column (migration 001), unlike players; adding one would 400.
 *
 * Throws (rather than returning a boolean) so the specific 0-row message can
 * reach the caller's UI; the sole caller (group-members edit modal) surfaces it
 * via its existing try/catch.
 */
export async function updateMembershipRest(membershipId: string, updates: Record<string, unknown>): Promise<void> {
  const base = getApiBase().replace(/\/functions\/v1\/?$/, '');
  const token = await getAccessToken();
  if (!base) throw new Error('API base URL is not configured.');
  if (!token) throw new Error('Session expired — sign in again.');
  const anonKey = getSupabaseAnonKey();
  const res = await fetch(
    `${base}/rest/v1/group_members?id=eq.${encodeURIComponent(membershipId)}`,
    {
      method: 'PATCH',
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}`, apikey: anonKey || token, Prefer: 'return=representation' },
      body: JSON.stringify(updates),
    }
  );
  if (!res.ok) {
    const text = await res.text().catch(() => '');
    throw new Error(`Failed to update membership: ${res.status} ${text}`);
  }
  // A PATCH matching 0 rows (RLS-filtered or id not found) returns 200 with an
  // empty array. Surface it instead of reporting a false "Saved".
  const rows = await res.json().catch(() => null);
  if (!Array.isArray(rows) || rows.length === 0) {
    throw new Error('Nothing was saved — the membership was not found or you do not have permission to edit it.');
  }
}

export type PlayerNames = {
  display_name: string;
  full_name: string | null;
  /** Global spectator ("Heckler", migration 055). Drives the chat author badge.
   *  boolean, not the smallint used by is_active/is_super_admin. */
  is_heckler: boolean;
};

/**
 * Resolve a set of player IDs to their display_name + full_name via
 * PostgREST. Returns a Map keyed by player_id. IDs that don't resolve
 * (deleted player, RLS blocks the row, etc.) are simply absent from the
 * map — callers should fall back to a placeholder like "—".
 *
 * Used by the GroupDetail screen to render the manually-recorded Cup
 * Champion AND the auto-computed Points Winner on each past-season card.
 * Both surfaces render `full_name`. Fire-and-forget on failure; returns
 * an empty map rather than throwing so a missing player never blocks the
 * rest of the page render.
 */
export async function getPlayerNames(playerIds: string[]): Promise<Map<string, PlayerNames>> {
  const unique = Array.from(new Set(playerIds.filter((id): id is string => !!id)));
  if (unique.length === 0) return new Map();
  const base = getApiBase().replace(/\/functions\/v1\/?$/, '');
  const token = await getAccessToken();
  if (!base || !token) return new Map();
  try {
    const anonKey = getSupabaseAnonKey();
    const inList = unique.map((id) => `"${id}"`).join(',');
    const res = await fetch(
      `${base}/rest/v1/players?id=in.(${inList})&select=id,display_name,full_name,is_heckler`,
      { headers: { Authorization: `Bearer ${token}`, apikey: anonKey || token } }
    );
    if (!res.ok) return new Map();
    const rows: { id: string; display_name: string; full_name: string | null; is_heckler: boolean | null }[] =
      await res.json();
    return new Map(rows.map((r) => [r.id, {
      display_name: r.display_name,
      full_name: r.full_name,
      // Coerce: a cached PWA build reading a pre-055 response would get
      // undefined here, and an undefined badge flag should read as "not a
      // heckler" rather than rendering as truthy-ish somewhere downstream.
      is_heckler: r.is_heckler === true,
    }]));
  } catch {
    return new Map();
  }
}

export async function listSeasons(groupId: string): Promise<Season[]> {
  try {
    const data = await apiFetch<{ seasons?: Season[] }>(
      `/seasons?group_id=${encodeURIComponent(groupId)}`
    );
    const all = data.seasons ?? [];
    // Hide future-dated seasons from the user-facing picker. The auto-rollover
    // job (migration 021) creates the next season ahead of time — sometimes
    // months early — so it sits dormant until its start_date arrives. Showing
    // it in the picker would let users select a season that hasn't started,
    // and would also trip GroupContext's auto-select fallback (which prefers
    // latest start_date when no current-as-of-today season is found).
    // windex-admin uses its own /seasons consumer (in src/api/groups.ts) and
    // intentionally keeps the unfiltered list so super admins can verify
    // newly-created future rows on GroupDetail.
    const today = new Date().toISOString().slice(0, 10);
    return all.filter((s) => !s.start_date || s.start_date <= today);
  } catch (e) {
    if (e instanceof ApiError && e.status === 404) return [];
    throw e;
  }
}

export type StandingRow = {
  season_id: string;
  group_id: string;
  player_id: string;
  player_name?: string;
  /** Full real name (e.g. "Joe Miller"); rendered as "F. Lastname" in the
   *  Standings row. Comes from players.full_name via get-standings v7+. */
  full_name?: string | null;
  rounds_played: number;
  wins: number;
  losses: number;
  ties: number;
  total_points: number;
  rank?: number;
};

export async function getStandings(seasonId: string, groupId?: string): Promise<StandingRow[]> {
  const params = new URLSearchParams({ season_id: seasonId });
  if (groupId) params.set('group_id', groupId);
  const data = await apiFetch<{ standings?: StandingRow[] }>(`/get-standings?${params}`);
  const list = data.standings ?? [];
  return list.map((row, i) => ({ ...row, rank: i + 1 }));
}

/* --- Leaderboard RPCs (migration 061) --- */

/**
 * POST a PostgREST RPC as the signed-in user. Errors carry PostgREST's
 * `message` (the RAISE text) and the HTTP status, like apiFetch; a 401 also
 * fires the unauthorized callback so an expired session signs out the same way.
 */
export async function rpcFetch<T>(fn: string, args: Record<string, unknown> = {}): Promise<T> {
  const base = getApiBase().replace(/\/functions\/v1\/?$/, '');
  if (!base) {
    throw new ApiError(0, 'Set EXPO_PUBLIC_LATE_ADD_API_URL or EXPO_PUBLIC_SUPABASE_URL in .env');
  }
  const token = await getAccessToken();
  if (!token) throw new ApiError(401, 'Sign in first');
  const anonKey = getSupabaseAnonKey();
  const path = `/rest/v1/rpc/${fn}`;
  const res = await fetch(`${base}${path}`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${token}`,
      apikey: anonKey || token,
    },
    body: JSON.stringify(args),
  });
  const text = await res.text();
  if (!res.ok) {
    let msg = text;
    try {
      const j = JSON.parse(text) as { message?: string };
      if (j?.message) msg = j.message;
    } catch {
      /* keep text */
    }
    if (res.status === 401 && onUnauthorized) onUnauthorized();
    throw new ApiError(res.status, msg, path);
  }
  // RETURNS VOID functions (e.g. cup_submit_pick) come back with an empty body.
  if (!text) return undefined as T;
  return JSON.parse(text) as T;
}

/** A standings row as the RPCs return it: StandingRow minus season_id/group_id. */
type RpcStandingRow = Omit<StandingRow, 'season_id' | 'group_id'>;

/** get_season_standings: one season, from the frozen snapshot when closed. */
export type SeasonStandingsPayload = {
  season_id: string;
  group_id: string;
  closed_at: string | null;
  source: 'live' | 'final';
  match_count: number;
  standings: StandingRow[];
  as_of: string;
};

export type BootstrapMe = {
  user_id: string;
  player_ids: string[];
  display_name: string | null;
  email: string | null;
  is_heckler: boolean;
  is_super_admin: boolean;
  memberships: { group_id: string; joined_at: string; is_admin: boolean }[];
};

export type BootstrapGroup = Group & { section_name: string | null };

/** get_leaderboard_bootstrap: everything app open needs, in one call. */
export type LeaderboardBootstrap = {
  me: BootstrapMe;
  groups: BootstrapGroup[];
  selected_group_id: string | null;
  seasons: Season[];
  selected_season_id: string | null;
  selected_season: SeasonStandingsPayload | null;
  as_of: string;
};

export type AllTimeStandings = {
  group_id: string;
  closed_seasons: string[];
  open_seasons: string[];
  standings: (StandingRow & { seasons_played?: number })[];
  as_of: string;
};

type RawSeasonStandings = Omit<SeasonStandingsPayload, 'standings'> & { standings: RpcStandingRow[] };

/** RPC rows omit season_id/group_id; StandingRow consumers expect them. */
function withSeasonKeys(p: RawSeasonStandings): SeasonStandingsPayload {
  return {
    ...p,
    standings: p.standings.map((r) => ({ ...r, season_id: p.season_id, group_id: p.group_id })),
  };
}

export async function getSeasonStandings(groupId: string, seasonId: string): Promise<SeasonStandingsPayload> {
  const raw = await rpcFetch<RawSeasonStandings>('get_season_standings', {
    p_group_id: groupId,
    p_season_id: seasonId,
  });
  return withSeasonKeys(raw);
}

export async function getLeaderboardBootstrap(groupId: string | null): Promise<LeaderboardBootstrap> {
  const raw = await rpcFetch<Omit<LeaderboardBootstrap, 'selected_season'> & { selected_season: RawSeasonStandings | null }>(
    'get_leaderboard_bootstrap',
    { p_group_id: groupId },
  );
  return {
    ...raw,
    groups: raw.groups.map((g) => ({ ...g, group_type: g.group_type ?? 'league' })),
    selected_season: raw.selected_season ? withSeasonKeys(raw.selected_season) : null,
  };
}

export async function getAllTimeStandings(groupId: string): Promise<AllTimeStandings> {
  const raw = await rpcFetch<Omit<AllTimeStandings, 'standings'> & { standings: (RpcStandingRow & { seasons_played?: number })[] }>(
    'get_all_time_standings',
    { p_group_id: groupId },
  );
  return {
    ...raw,
    // season_id is meaningless across seasons; kept '' so the row satisfies StandingRow.
    standings: raw.standings.map((r) => ({ ...r, season_id: '', group_id: raw.group_id })),
  };
}

export type EventSummary = {
  id: string;
  external_event_id?: string | null;
  source_app?: string | null;
  round_date: string;
  group_id: string;
  group_name?: string;
  season_id?: string | null;
  season_name?: string | null;
  status: string;
  is_signature_event?: number;
  is_tournament?: number;
  tournament_buyin?: number | null;
};

export type EventDetail = {
  id: string;
  round_date: string;
  group_id: string;
  group_name?: string;
  season_id?: string | null;
  season_name?: string | null;
  status: string;
  is_signature_event?: number;
  is_tournament?: number;
  tournament_buyin?: number | null;
  results: EventResult[];
};

export type EventResult = {
  player_id: string;
  player_name?: string | null;
  score_value: number | null;
  score_override: number | null;
  game_points?: number | null;
  result_type?: string | null;
};

export type PlayerStandingsHistory = {
  player_id: string;
  player_name: string | null;
  total_points: number;
  rounds_played: number;
  history: {
    event_id: string;
    round_date: string;
    effective_points: number;
    score_value: number | null;
    score_override: number | null;
    source_app?: string;
  }[];
};

export async function listEvents(params: {
  group_id?: string;
  season_id?: string;
}): Promise<EventSummary[]> {
  const q = new URLSearchParams();
  Object.entries(params).forEach(([k, v]) => { if (v) q.set(k, v); });
  const query = q.toString();
  try {
    const data = await apiFetch<{ events?: EventSummary[] }>(query ? `/events?${query}` : '/events');
    return data.events ?? [];
  } catch (e) {
    if (e instanceof ApiError && e.status === 404) return [];
    throw e;
  }
}

export async function getEvent(eventId: string): Promise<EventDetail> {
  return apiFetch<EventDetail>(`/events/${eventId}`);
}

export async function getPlayerHistory(
  groupId: string, seasonId: string, playerId: string
): Promise<PlayerStandingsHistory> {
  const params = new URLSearchParams({ group_id: groupId, season_id: seasonId, player_id: playerId });
  return apiFetch<PlayerStandingsHistory>(`/standings-player-history?${params}`);
}

export async function computeMoneyDeltas(leagueRoundId: string) {
  return apiFetch<{ league_round_id: string; computed: boolean; updated?: number; reason?: string }>(
    '/compute-money-deltas', { method: 'POST', body: JSON.stringify({ league_round_id: leagueRoundId }) }
  );
}

export async function generatePaymentRequests(leagueRoundId: string) {
  return apiFetch<{
    league_round_id: string;
    requests: { from_player_id: string; to_player_id: string; amount_cents: number }[];
  }>('/generate-payment-requests', { method: 'POST', body: JSON.stringify({ league_round_id: leagueRoundId }) });
}

/* --- Broadcast Notes --- */

export type BroadcastNotesFactCheckAnnotation = {
  id: string;
  status: 'verified' | 'wrong' | 'ambiguous' | 'unverifiable';
  correction?: string;
  reasoning: string;
};

export type BroadcastNotesResponse = {
  notes: string;
  generated_at: string;
  spotlight_names: string[];
  // Added by the Perplexity fact-check pass. Optional so existing callers that
  // ignore it keep working; present on every successful generation.
  fact_check?: {
    annotations: BroadcastNotesFactCheckAnnotation[];
    status: 'ok';
    perplexity_model: string;
    claude_model: string;
  };
};

/**
 * Generate LLM playoff commentary for 2-6 players in a group. Caller must be
 * an authenticated member of the group (enforced server-side). The Edge
 * Function computes group-scoped stats and calls the Anthropic API.
 */
export async function generateBroadcastNotes(
  groupId: string,
  playerIds: string[]
): Promise<BroadcastNotesResponse> {
  return apiFetch<BroadcastNotesResponse>('/generate-broadcast-notes', {
    method: 'POST',
    body: JSON.stringify({ group_id: groupId, player_ids: playerIds }),
  });
}

export { seasonLabel } from './seasonLabel';

/* --- Championship results --- */

/** One row of a season's championship finish order (migration 032).
 *  Ties share a place; the next place skips ahead (1, 2, 2, 4...). */
export type ChampionshipResult = {
  season_id: string;
  group_id: string;
  player_id: string;
  /** NULL only for award-only rows (historical Socks, field size unknown — 046). */
  place: number | null;
  /** FJ Socks: explicit last-place award (migration 046). */
  is_last_place: boolean;
  /** Embedded season dates for labeling (PostgREST FK embed). */
  seasons: { start_date: string; end_date: string } | null;
};

/**
 * Fetch championship placements via PostgREST (SELECT is open to any
 * authenticated user per migration 032's RLS). Filter by group and/or
 * player; same auth-header pattern as getPlayerNames. Returns [] on any
 * failure so a missing table read never blocks a page render.
 */
export async function getChampionshipResults(filter: {
  player_id?: string;
  group_id?: string;
}): Promise<ChampionshipResult[]> {
  const base = getApiBase().replace(/\/functions\/v1\/?$/, '');
  const token = await getAccessToken();
  if (!base || !token) return [];
  try {
    const anonKey = getSupabaseAnonKey();
    const params = new URLSearchParams({
      // place.asc puts NULLs last (Postgres default), so award-only Socks
      // rows naturally sort to the end of each season's finish order.
      select: 'season_id,group_id,player_id,place,is_last_place,seasons(start_date,end_date)',
      order: 'season_id.asc,place.asc',
    });
    if (filter.player_id) params.set('player_id', `eq.${filter.player_id}`);
    if (filter.group_id) params.set('group_id', `eq.${filter.group_id}`);
    const res = await fetch(`${base}/rest/v1/championship_results?${params}`, {
      headers: { Authorization: `Bearer ${token}`, apikey: anonKey || token },
    });
    if (!res.ok) return [];
    return (await res.json()) as ChampionshipResult[];
  } catch {
    return [];
  }
}

/** Places shared by ≥2 rows (i.e. ties) within one season's rows.
 *  NULL-place (award-only) rows join no ties. */
export function tiedPlaces(rows: ChampionshipResult[]): Set<number> {
  const counts = new Map<number, number>();
  for (const r of rows) {
    if (r.place === null) continue;
    counts.set(r.place, (counts.get(r.place) ?? 0) + 1);
  }
  const tied = new Set<number>();
  counts.forEach((c, place) => {
    if (c > 1) tied.add(place);
  });
  return tied;
}

/** "1st" / "2nd" / "3rd" / "4th"…, with a "T-" prefix when tied. */
export function ordinalPlace(place: number, tied: boolean): string {
  const mod100 = place % 100;
  const mod10 = place % 10;
  const suffix =
    mod100 >= 11 && mod100 <= 13
      ? 'th'
      : mod10 === 1
        ? 'st'
        : mod10 === 2
          ? 'nd'
          : mod10 === 3
            ? 'rd'
            : 'th';
  return `${tied ? 'T-' : ''}${place}${suffix}`;
}

/* --- Points Analysis --- */

export type PointsAnalysisResponse = {
  group_id: string;
  player_a: { id: string; display_name: string };
  player_b: { id: string; display_name: string };
  lifetime: {
    rounds_together: number;
    player_a_total_points: number;
    player_b_total_points: number;
    net_points: number;
    player_a_wins: number;
    player_b_wins: number;
    ties: number;
  };
  by_season: {
    season_id: string | null;
    season_name: string;
    rounds_together: number;
    player_a_total_points: number;
    player_b_total_points: number;
    net_points: number;
    player_a_wins: number;
    player_b_wins: number;
    ties: number;
    rounds: {
      league_round_id: string;
      round_date: string;
      player_a_points: number;
      player_b_points: number;
      net: number;
    }[];
  }[];
};

export async function getPointsAnalysis(
  groupId: string,
  playerAId: string,
  playerBId: string,
  seasonId?: string,
  excludeSigEvents = true
): Promise<PointsAnalysisResponse> {
  const params = new URLSearchParams({ group_id: groupId, player_a_id: playerAId, player_b_id: playerBId });
  if (seasonId) params.set('season_id', seasonId);
  params.set('exclude_signature_events', String(excludeSigEvents));
  return apiFetch<PointsAnalysisResponse>(`/get-points-analysis?${params}`);
}

/* --- Points Matrix --- */

export type PointsMatrixPlayer = { id: string; display_name: string };
export type PointsMatrixCell = { net: number; rounds: number };
export type PointsMatrixMatchup = { player_a: string; player_b: string; net: number; rounds: number; avg_per_round: number };

export type PointsMatrixResponse = {
  group_id: string;
  season_id: string | null;
  exclude_signature_events: boolean;
  players: PointsMatrixPlayer[];
  cells: Record<string, Record<string, PointsMatrixCell>>;
  matchups: PointsMatrixMatchup[];
};

export async function getPointsMatrix(groupId: string, seasonId?: string, excludeSigEvents = true): Promise<PointsMatrixResponse> {
  const params = new URLSearchParams({ group_id: groupId });
  if (seasonId) params.set('season_id', seasonId);
  params.set('exclude_signature_events', String(excludeSigEvents));
  return apiFetch<PointsMatrixResponse>(`/get-points-matrix?${params}`);
}
