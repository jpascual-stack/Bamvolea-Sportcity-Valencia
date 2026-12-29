// Edge Function: crear y eliminar cuentas y cambiar contraseñas desde "Equipo y accesos".
//
// Crear usuarios exige la clave service_role, que nunca puede estar en la web:
// por eso se hace aquí. Solo responde a administradores con sesión iniciada.
// No necesita secrets: SUPABASE_URL, SUPABASE_ANON_KEY y
// SUPABASE_SERVICE_ROLE_KEY ya existen en todas las Edge Functions.
import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};
const reply = (body: unknown) =>
  new Response(JSON.stringify(body), { headers: { ...corsHeaders, "Content-Type": "application/json" } });

function passwordProblem(p: unknown): string | null {
  if (typeof p !== "string" || p.length < 8) return "La contraseña debe tener al menos 8 caracteres.";
  if (/^(.)\1+$/.test(p) || /^(?:12345678|87654321|password|contraseña|qwerty)/i.test(p)) return "Esa contraseña es demasiado fácil de adivinar.";
  return null;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  try {
    const url = Deno.env.get("SUPABASE_URL")!;
    const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
    const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });

    const { data: { user } } = await admin.auth.getUser(token);
    if (!user) return reply({ error: "Tu sesión ha caducado. Vuelve a entrar." });
    const { data: me } = await admin.from("profiles").select("role, full_name").eq("id", user.id).maybeSingle();
    if (me?.role !== "admin") return reply({ error: "Solo un administrador puede gestionar accesos." });

    const { action, email, password, id } = await req.json();

    if (action === "eliminar") {
      if (!id || id === user.id) return reply({ error: "No puedes eliminar tu propia cuenta." });
      const { error } = await admin.auth.admin.deleteUser(String(id));
      return reply(error ? { error: error.message } : { id });
    }

    const problem = passwordProblem(password);
    if (problem) return reply({ error: problem });

    if (action === "crear") {
      const mail = String(email ?? "").trim().toLowerCase();
      if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(mail)) return reply({ error: "Revisa el correo electrónico." });
      const { data, error } = await admin.auth.admin.createUser({ email: mail, password, email_confirm: true });
      if (error) {
        return reply({ error: /already|exists|registered/i.test(error.message) ? "Ya existe una cuenta con ese correo: búscala en la lista de abajo." : error.message });
      }
      return reply({ id: data.user.id });
    }

    if (action === "contrasena") {
      const { data, error } = await admin.auth.admin.updateUserById(String(id), { password });
      if (error) return reply({ error: error.message });
      await admin.from("activity_log").insert({
        user_id: user.id, user_name: me.full_name, action: "contrasena", entity: "acceso", entity_id: id, label: data.user.email,
      });
      return reply({ id });
    }
    return reply({ error: "Acción no reconocida." });
  } catch (e) {
    return reply({ error: e instanceof Error ? e.message : "Error inesperado." });
  }
});
