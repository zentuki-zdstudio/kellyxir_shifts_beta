import { createClient } from 'npm:@supabase/supabase-js@2.119.2';

const url = Deno.env.get('SUPABASE_URL');
const secretKeys = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') || '{}');
const serviceKey = secretKeys.default || Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
const appUrl = Deno.env.get('KELLYXIR_APP_URL');
const appOrigin = appUrl ? new URL(appUrl).origin : '';

function json(status: number, payload: unknown, origin: string | null) {
  return new Response(JSON.stringify(payload), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      'Vary': 'Origin',
      ...(origin === appOrigin ? { 'Access-Control-Allow-Origin': appOrigin } : {}),
      'Access-Control-Allow-Headers': 'apikey, authorization, content-type, x-client-info',
      'Access-Control-Allow-Methods': 'POST, OPTIONS',
    },
  });
}

Deno.serve(async (req) => {
  const origin = req.headers.get('Origin');
  if (!url || !serviceKey || !appUrl) return json(503, { error: 'Pozvánky zatím nejsou nastavené.' }, origin);
  if (origin && origin !== appOrigin) return json(403, { error: 'Nepovolená adresa aplikace.' }, origin);
  if (req.method === 'OPTIONS') return json(200, { ok: true }, origin);
  if (req.method !== 'POST') return json(405, { error: 'Nepovolená metoda.' }, origin);
  const token = req.headers.get('Authorization')?.match(/^Bearer\s+(.+)$/i)?.[1];
  if (!token) return json(401, { error: 'Přihlas se znovu.' }, origin);

  const admin = createClient(url, serviceKey, { auth: { autoRefreshToken: false, persistSession: false } });
  const { data: verified, error: authError } = await admin.auth.getUser(token);
  if (authError || !verified.user) return json(401, { error: 'Přihlas se znovu.' }, origin);
  const { data: caller, error: callerError } = await admin.from('kellyxir_staff_accounts')
    .select('role,active,password_ready').eq('user_id', verified.user.id).maybeSingle();
  if (callerError) return json(500, { error: 'Oprávnění se nepodařilo ověřit.' }, origin);
  if (!caller?.active || !caller.password_ready || caller.role !== 'manager') {
    return json(403, { error: 'Pozvánku může odeslat pouze manažer.' }, origin);
  }

  let input: Record<string, unknown>;
  try {
    input = await req.json();
    if (!input || typeof input !== 'object' || input.action !== 'invite') throw Error();
  } catch {
    return json(400, { error: 'Neplatné údaje pozvánky.' }, origin);
  }
  const email = String(input.email ?? '').trim().toLowerCase();
  const fullName = String(input.fullName ?? '').trim();
  const role = String(input.role ?? '');
  const phone = String(input.phone ?? '').trim();
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) || email.length > 120 ||
      fullName.length < 2 || fullName.length > 80 || !['hpp','brigade'].includes(role) || phone.length > 30) {
    return json(400, { error: 'Zkontroluj jméno, e-mail a pracovní poměr.' }, origin);
  }

  const { data: existing, error: lookupError } = await admin.from('kellyxir_staff_accounts')
    .select('user_id').eq('email', email).maybeSingle();
  if (lookupError) return json(500, { error: 'Účet se nepodařilo ověřit.' }, origin);
  if (existing) return json(409, { error: 'Pro tento e-mail už účet existuje.' }, origin);

  const nonce = crypto.randomUUID();
  const bookings = admin.from('kellyxir_pending_invites');
  await bookings.delete().eq('email',email).lt('expires_at',new Date().toISOString());
  const { error: reserveError } = await bookings.insert({ email, nonce, full_name:fullName, role, phone });
  if (reserveError) return json(reserveError.code === '23505' ? 409 : 500,
    { error: reserveError.code === '23505' ? 'Pozvánka na tento e-mail se právě odesílá.' : 'Pozvánku se nepodařilo připravit.' }, origin);

  try {
    const { data, error } = await admin.auth.admin.inviteUserByEmail(email, {
      redirectTo: appUrl,
      data: { kellyxir_invite: nonce },
    });
    if (error || !data.user) {
      const duplicate = error?.code === 'email_exists' || error?.code === 'user_already_exists';
      if (error) console.error('Staff invitation failed', error.code, error.status);
      return json(duplicate ? 409 : 502, {
        error: duplicate ? 'Pro tento e-mail už existuje účet v Supabase.' :
          'Supabase pozvánku neodeslal. Zkontroluj nastavení odesílání e-mailů.',
      }, origin);
    }
    const { data: profile, error: profileError } = await admin.from('kellyxir_staff_accounts')
      .select('user_id').eq('user_id',data.user.id).maybeSingle();
    if (profileError || !profile) return json(500, { error: 'Založení profilu se nepodařilo potvrdit.' }, origin);
    return json(200, { invited: true, userId: data.user.id }, origin);
  } finally {
    await bookings.delete().eq('nonce',nonce);
  }
});
