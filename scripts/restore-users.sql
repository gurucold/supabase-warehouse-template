-- The people who can sign in, one line each, for the comparison after a restore (scripts/restore-users.sh, WH-759). Read only.
-- Columns: profile id, name, mobile number, state, role, ids of the assigned customers, names of the assigned customers.
-- :hidden is HIDDEN_SIGNS of scripts/shown-text.sh: no name can hold a tab, a line end or a sign the terminal would obey.
SELECT p.id
  || E'\t' || COALESCE(NULLIF(btrim(regexp_replace(COALESCE(p.name, ''), :'hidden', ' ', 'g')), ''), '(no name)')
  || E'\t' || regexp_replace(p.mobile, :'hidden', ' ', 'g')
  || E'\t' || CASE WHEN p.deleted_at IS NOT NULL THEN 'deleted' WHEN NOT p.active THEN 'switched off'
                   WHEN p.enrollment_status <> 'approved' THEN p.enrollment_status ELSE 'active' END
  || E'\t' || p.role::text
  || E'\t' || COALESCE(c.ids, '')
  || E'\t' || COALESCE(c.names, 'none')
FROM public.user_profiles p
LEFT JOIN LATERAL (
  SELECT string_agg(a.customer_id::text, ',' ORDER BY a.customer_id) AS ids,
         string_agg(btrim(regexp_replace(COALESCE(k.name, a.customer_name, '(no name)'), :'hidden', ' ', 'g')), ', ' ORDER BY k.name, a.customer_id) AS names
    FROM public.users_customers_new a LEFT JOIN public.customers k ON k.id = a.customer_id
   WHERE a.user_profile_id = p.id AND a.active
) c ON true
WHERE NOT p.is_service_account
ORDER BY p.name, p.id;
