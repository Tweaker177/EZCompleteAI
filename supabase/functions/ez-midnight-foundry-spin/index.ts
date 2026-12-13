import { createClient } from 'npm:@supabase/supabase-js@2.89.0';

function requiredEnv(name: string): string {
  const value = Deno.env.get(name);
  if (!value) throw new Error(`Missing ${name}`);
  return value;
}

const url = requiredEnv('SUPABASE_URL');
const options = { auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false } };
const authClient = createClient(url, requiredEnv('SUPABASE_ANON_KEY'), options);
const settlement = createClient(url, requiredEnv('SUPABASE_SERVICE_ROLE_KEY'), options);

// Match BRPenguinParadeEngine.c. These wire IDs are shared by the two themes;
// the iOS client maps them to Foundry art and labels on the Foundry screen.
const symbols = ['snowflake', 'fish', 'igloo', 'cocoa', 'seal', 'whale', 'chick', 'emperor', 'egg'] as const;
const weights = [26, 22, 19, 16, 12, 8, 5, 3];
const weightTotal = weights.reduce((sum, weight) => sum + weight, 0);
const scatter = 8;
const paylines = [
  [1,1,1,1,1], [0,0,0,0,0], [2,2,2,2,2], [0,1,2,1,0], [2,1,0,1,2],
  [0,0,1,2,2], [2,2,1,0,0], [1,0,0,0,1], [1,2,2,2,1],
];
const pay = [
  [11,30,98], [15,41,125], [20,55,160], [26,75,213],
  [41,123,338], [69,214,640], [129,405,1290], [258,854,3200],
];
const bets = [1, 5, 10, 15, 25, 50, 75, 125];

function uniform(upper: number): number {
  const sample = new Uint32Array(1);
  const limit = 0x100000000 - (0x100000000 % upper);
  do { crypto.getRandomValues(sample); } while (sample[0] >= limit);
  return sample[0] % upper;
}

function plainSymbol(): number {
  let roll = uniform(weightTotal);
  for (let symbol = 0; symbol < weights.length; symbol++) {
    if (roll < weights[symbol]) return symbol;
    roll -= weights[symbol];
  }
  throw new Error('Invalid Foundry symbol weights');
}

function rollSpin(lines: number) {
  const cells = Array.from({ length: 5 }, () => [0, 0, 0]);
  const cores: [number, number][] = [];
  for (let reel = 0; reel < 5; reel++) {
    for (let row = 0; row < 3; row++) {
      if (uniform(10000) < 336) {
        cells[reel][row] = scatter;
        cores.push([reel, row]);
      } else {
        cells[reel][row] = plainSymbol();
      }
    }
  }
  while (cores.length > 5) {
    const pick = uniform(cores.length);
    const [reel, row] = cores[pick];
    cells[reel][row] = plainSymbol();
    cores[pick] = cores[cores.length - 1];
    cores.pop();
  }

  const wins: { index: number; rows: number[]; symbol: typeof symbols[number]; matches: number; units: number }[] = [];
  let units = 0;
  for (let index = 0; index < lines; index++) {
    const rows = paylines[index];
    const symbol = cells[0][rows[0]];
    if (symbol === scatter) continue;
    let matches = 1;
    while (matches < 5 && cells[matches][rows[matches]] === symbol) matches++;
    if (matches < 3) continue;
    const lineUnits = pay[symbol][matches - 3];
    units += lineUnits;
    wins.push({ index, rows, symbol: symbols[symbol], matches, units: lineUnits });
  }
  const awarded = cores.length === 3 ? 5 + uniform(4)
    : cores.length === 4 ? 14 + uniform(3)
    : cores.length === 5 ? 25 + uniform(6) : 0;
  return { reels: cells.map((column) => column.map((symbol) => symbols[symbol])), wins, units, awarded, scatterCount: cores.length };
}

function json(body: Record<string, unknown>, status = 200, headers: Record<string, string> = {}): Response {
  return Response.json(body, { status, headers: { 'Cache-Control': 'no-store', ...headers } });
}

async function rpc(userId: string, action: string, inputs: Record<string, unknown> = {}) {
  return await settlement.rpc('ez_midnight_foundry', { p_user_id: userId, p_action: action, p_data: inputs });
}

function dbError(error: { code: string; message: string }): Response {
  const statuses: Record<string, number> = { P0400: 400, P0402: 402, P0403: 403, P0409: 409 };
  if (Object.hasOwn(statuses, error.code)) return json({ reason: error.message }, statuses[error.code]);
  console.error('Midnight Foundry RPC failed:', error.code);
  return json({ reason: 'Midnight Foundry is temporarily unavailable. Refresh before trying again.' }, 503);
}

Deno.serve(async (req) => {
  if (req.method !== 'POST') return json({ reason: 'Use POST' }, 405, { 'Allow': 'POST' });
  const token = /^Bearer\s+(\S+)$/i.exec(req.headers.get('Authorization') ?? '')?.[1];
  if (!token) return json({ reason: 'Sign in to play Midnight Foundry.' }, 401);

  try {
    // Validate the access token against Supabase Auth; never trust a body user ID.
    const { data: { user }, error: authError } = await authClient.auth.getUser(token);
    if (authError?.status && authError.status >= 500) {
      return json({ reason: 'Sign-in verification is temporarily unavailable.' }, 503);
    }
    if (authError || !user) return json({ reason: 'Sign in to play Midnight Foundry.' }, 401);

    let parsed: unknown;
    try { parsed = await req.json(); } catch { return json({ reason: 'Invalid JSON body' }, 400); }
    if (typeof parsed !== 'object' || parsed === null || Array.isArray(parsed)) {
      return json({ reason: 'Expected a JSON object' }, 400);
    }
    const body = parsed as Record<string, unknown>;
    const action = Object.hasOwn(body, 'action') ? body.action : 'spin';
    if (action === 'status') {
      const { data, error } = await rpc(user.id, 'status');
      if (error) return dbError(error);
      const { revision: _revision, ...state } = data;
      return json(state);
    }
    if (action === 'pick') {
      const card = body.card;
      if (typeof card !== 'number' || !Number.isInteger(card) || card < 0 || card > 2) {
        return json({ reason: 'Invalid core pick' }, 400);
      }
      const cards = [2, 3, 5];
      for (let i = cards.length - 1; i > 0; i--) {
        const j = uniform(i + 1);
        [cards[i], cards[j]] = [cards[j], cards[i]];
      }
      const { data, error } = await rpc(user.id, 'pick', { multiplier: cards[card] });
      return error ? dbError(error) : json({ ...data, cards });
    }
    if (action !== 'spin') return json({ reason: 'Invalid Midnight Foundry action' }, 400);
    const lines = body.lines;
    const bet = body.bet_per_line;
    if (typeof lines !== 'number' || !Number.isInteger(lines) || lines < 1 || lines > 9 ||
        typeof bet !== 'number' || !bets.includes(bet)) {
      return json({ reason: 'Invalid Midnight Foundry bet' }, 400);
    }

    const { data: state, error: statusError } = await rpc(user.id, 'status');
    if (statusError) return dbError(statusError);
    const outcome = rollSpin(lines);
    const { data: result, error } = await rpc(user.id, 'spin', {
      revision: state.revision,
      lines,
      bet_per_line: bet,
      pay_units: outcome.units,
      scatter_count: outcome.scatterCount,
      win_lines: outcome.wins.length,
      free_spins_awarded: outcome.awarded,
    });
    if (error) return dbError(error);
    const factor = result.multiplier || 1;
    const winning_lines = outcome.wins.map(({ units, ...line }) => ({ ...line, coins: units * bet * factor }));
    return json({ ...result, reels: outcome.reels, winning_lines, scatter_count: outcome.scatterCount });
  } catch (error) {
    console.error('Midnight Foundry request failed:', error instanceof Error ? error.name : 'UnknownError');
    return json({ reason: 'Midnight Foundry is temporarily unavailable. Refresh before trying again.' }, 503);
  }
});
