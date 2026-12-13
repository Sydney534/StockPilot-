-- Tighten execution permissions for Professional-plan helper functions.
-- The permission-check helper is required by authenticated RLS policies.
-- The validation function is trigger-only and must not be callable through RPC.

revoke all on function public.has_professional_stockpilot_access()
from public, anon;
grant execute on function public.has_professional_stockpilot_access()
to authenticated, service_role;

revoke all on function public.validate_professional_staff_permissions()
from public, anon, authenticated;
