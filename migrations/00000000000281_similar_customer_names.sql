-- Migration 281: similar customer names when the customer search finds nothing (topic "similar_customer_names", WH-647).
--
-- A new read, public.search_similar_customers, beside public.search_customers, which does not change. A customer picker asks it only after
-- the exact search answered with no row; it gives at most 5 customers whose names are close to the searched text, closest first.
--   * Who may call, and which customers: exactly as search_customers (migration 147). authorize_rpc admits administrators, supervisors and
--     staff (its staff entry, migrations/definitions/00_authorize_rpc.sql) and refuses a customer account. Deactivated customers only with
--     p_include_inactive and only for administrators, supervisors and staff; soft-deleted customers never. Same row shape, same answer shape.
--   * Nothing when the searched text has fewer than 3 letters or digits (spaces and punctuation not counted) or no letter at all, so a
--     number never gets similar names (a nearly right mobile number is someone else's), and nothing when search_customers itself would
--     answer any row for this caller with the same arguments. At most 5 rows, whatever p_limit says.
--   * What counts as similar is utils.similar_name_differences, a plain function of its own so the rule can be tuned and tested on a list of
--     names: the searched words and the name in lower case without punctuation; English letters also by sound (double letters, sh = s,
--     x = ks = ksh, ee = i, oo = u, w = v, ph = f, z = j, h after a consonant or at the end of a word); every typed word needs a close
--     word of the name, in any order, the last one also as the beginning of a longer word; one missing, extra, wrong letter or swapped pair
--     is one difference, 1 allowed for words of 3 to 6 letters (with 3 letters the first must be the same), 2 from 7, none below 3; joined
--     or split words (Ram Dev / Ramdev) are the same. Gujarati and Devanagari letters and their vowel signs count as letters (by code point
--     ranges, not by the database's locale), Gujarati and Devanagari digits as digits. No extension is used.
--   * Order: fewest differences, then names that begin with the first typed word, then by name and id.
-- Neither the searched text nor a name is ever logged. The helpers are not callable by anon or authenticated.
-- The app knows the server has it from schemaHead (get-public-config): this file's number.

-- The form names are compared in: lower case; Gujarati and Devanagari digits as 0-9; zero-width joiners removed; every character that is not
-- a letter, a vowel sign or a digit becomes a space; spaces collapsed.
CREATE FUNCTION utils.similar_name_form(p_text text) RETURNS text
    LANGUAGE sql IMMUTABLE PARALLEL SAFE
    SET search_path TO ''
    AS $$
    SELECT pg_catalog.btrim(pg_catalog.regexp_replace(pg_catalog.regexp_replace(
        pg_catalog.translate(pg_catalog.lower(COALESCE(p_text, '')),
            U&'\0AE6\0AE7\0AE8\0AE9\0AEA\0AEB\0AEC\0AED\0AEE\0AEF\0966\0967\0968\0969\096A\096B\096C\096D\096E\096F\200C\200D',
            '01234567890123456789'),
        '[^a-z0-9\u00C0-\u00D6\u00D8-\u00F6\u00F8-\u024F\u0900-\u0963\u0971-\u097F\u0A81-\u0AE5\u0AF9-\u0AFF]+', ' ', 'g'),
        ' {2,}', ' ', 'g'));
$$;

-- The "sounds the same" form of a compared text: English letters only, Gujarati and other letters are left as they are.
CREATE FUNCTION utils.similar_name_sound(p_form text) RETURNS text
    LANGUAGE sql IMMUTABLE PARALLEL SAFE
    SET search_path TO ''
    AS $$
    SELECT CASE WHEN s = '' THEN COALESCE(p_form, '') ELSE s END
    FROM (SELECT pg_catalog.regexp_replace(
            pg_catalog.replace(pg_catalog.replace(
              pg_catalog.regexp_replace(
                pg_catalog.regexp_replace(
                  pg_catalog.replace(pg_catalog.replace(pg_catalog.replace(pg_catalog.replace(COALESCE(p_form, ''),
                    'x', 'ks'), 'ph', 'f'), 'w', 'v'), 'z', 'j'),
                  '([bcdfgjklmnpqrstvy])h', '\1', 'g'),
                'h( |$)', '\1', 'g'),
              'ee', 'i'), 'oo', 'u'),
            '([a-z])\1+', '\1', 'g') AS s) x;
$$;

-- Differences between a typed word and a word of the name: missing, extra or wrong letters and swapped pairs, each one (optimal string
-- alignment), counted only up to p_max: any larger count is answered as p_max + 1. With p_prefix the word may be the beginning of a longer one.
CREATE FUNCTION utils.similar_name_edits(p_typed text, p_word text, p_max integer, p_prefix boolean) RETURNS integer
    LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
    SET search_path TO ''
    AS $$
DECLARE
    a text[] := pg_catalog.string_to_array(p_typed, NULL);
    b text[] := pg_catalog.string_to_array(p_word, NULL);
    m integer := COALESCE(pg_catalog.array_length(a, 1), 0);
    n integer := COALESCE(pg_catalog.array_length(b, 1), 0);
    lim integer := GREATEST(p_max, 0);
    prev2 integer[];
    prev integer[];
    cur integer[];
    i integer;
    j integer;
    v integer;
    row_min integer;
    best integer;
    v_part text;
BEGIN
    IF p_prefix THEN
        n := LEAST(n, m + lim);
    ELSIF abs(m - n) > lim THEN
        RETURN lim + 1;
    END IF;
    IF n < m - lim THEN RETURN lim + 1; END IF;
    -- Each typed letter that the word does not hold at all needs a difference of its own: a cheap refusal before the full count.
    row_min := 0;
    v_part := pg_catalog.left(p_word, n);
    FOR i IN 1 .. m LOOP
        IF pg_catalog.strpos(v_part, a[i]) = 0 THEN
            row_min := row_min + 1;
            IF row_min > lim THEN RETURN lim + 1; END IF;
        END IF;
    END LOOP;
    prev := pg_catalog.array_fill(lim + 1, ARRAY[n + 1], ARRAY[0]);
    FOR j IN 0 .. LEAST(n, lim) LOOP prev[j] := j; END LOOP;
    FOR i IN 1 .. m LOOP
        cur := pg_catalog.array_fill(lim + 1, ARRAY[n + 1], ARRAY[0]);
        cur[0] := LEAST(i, lim + 1);
        row_min := cur[0];
        FOR j IN GREATEST(1, i - lim) .. LEAST(n, i + lim) LOOP
            v := LEAST(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + CASE WHEN a[i] = b[j] THEN 0 ELSE 1 END);
            IF i > 1 AND j > 1 AND a[i] = b[j - 1] AND a[i - 1] = b[j] THEN
                v := LEAST(v, prev2[j - 2] + 1);
            END IF;
            cur[j] := LEAST(v, lim + 1);
            row_min := LEAST(row_min, cur[j]);
        END LOOP;
        IF row_min > lim THEN RETURN lim + 1; END IF;
        prev2 := prev;
        prev := cur;
    END LOOP;
    IF p_prefix THEN
        best := lim + 1;
        FOR j IN 0 .. n LOOP best := LEAST(best, prev[j]); END LOOP;
    ELSE
        best := prev[n];
    END IF;
    RETURN LEAST(best, lim + 1);
END;
$$;

-- The searched text, prepared once per search: one entry per way of reading it, the typed words as they are and each two neighbouring
-- typed words joined (Ramdev is also Ram Dev). An entry lists its words as "<allowed differences>:<first letter must match, f or ->:<sound form>",
-- separated by spaces; the allowed differences come from the typed word's own letters: none below 3, 1 up to 6, 2 from 7.
CREATE FUNCTION utils.similar_name_query(p_search text) RETURNS text[]
    LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE
    SET search_path TO ''
    AS $$
DECLARE
    v_typed text[] := pg_catalog.string_to_array(utils.similar_name_form(p_search), ' ');
    v_count integer := COALESCE(pg_catalog.array_length(v_typed, 1), 0);
    v_result text[] := ARRAY[]::text[];
    v_entry text[];
    v_word text;
    v_len integer;
    v_join integer;
    w integer;
BEGIN
    IF v_count = 0 OR v_typed[1] = '' THEN RETURN v_result; END IF;
    FOR v_join IN 0 .. v_count - 1 LOOP
        v_entry := ARRAY[]::text[];
        FOR w IN 1 .. v_count LOOP
            CONTINUE WHEN v_join > 0 AND w = v_join + 1;
            v_word := CASE WHEN w = v_join THEN v_typed[w] || v_typed[w + 1] ELSE v_typed[w] END;
            v_len := pg_catalog.char_length(v_word);
            v_entry := v_entry || (CASE WHEN v_len < 3 THEN '0' WHEN v_len <= 6 THEN '1' ELSE '2' END
                || CASE WHEN v_len = 3 THEN ':f:' ELSE ':-:' END || utils.similar_name_sound(v_word));
        END LOOP;
        v_result := v_result || pg_catalog.array_to_string(v_entry, ' ');
    END LOOP;
    RETURN v_result;
END;
$$;

-- How many differences make a name similar to a prepared search (utils.similar_name_query), or NULL when it is not similar: every typed
-- word needs a close word of the name (or two neighbouring name words joined, Ram Dev is also Ramdev), in any order; the last typed word
-- may be the beginning of a longer one; the fewest differences of all the ways of reading the search.
CREATE FUNCTION utils.similar_name_match(p_query text[], p_name text) RETURNS integer
    LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE
    SET search_path TO ''
    AS $$
DECLARE
    -- The sound form of the whole name: the rules work within a word, so its words are the sound forms of the name's words.
    v_words text[] := pg_catalog.string_to_array(utils.similar_name_sound(utils.similar_name_form(p_name)), ' ');
    v_tokens text[] := ARRAY[]::text[];
    v_lengths integer[] := ARRAY[]::integer[];
    v_len integer;
    v_entry text[];
    v_word text;
    v_first boolean;
    v_best integer;
    v_total integer;
    v_word_best integer;
    v_max integer;
    q integer;
    w integer;
    t integer;
BEGIN
    IF COALESCE(pg_catalog.array_length(p_query, 1), 0) = 0 OR COALESCE(v_words[1], '') = '' THEN RETURN NULL; END IF;
    FOR t IN 1 .. pg_catalog.array_length(v_words, 1) LOOP
        CONTINUE WHEN v_words[t] = '';
        v_tokens := v_tokens || v_words[t];
        -- Two neighbouring words joined; a letter doubled across the join counts once, as within a word.
        IF t > 1 AND v_words[t - 1] <> '' THEN
            v_tokens := v_tokens || CASE WHEN pg_catalog.right(v_words[t - 1], 1) = pg_catalog.left(v_words[t], 1) AND v_words[t] ~ '^[a-z]'
                                         THEN v_words[t - 1] || pg_catalog.substr(v_words[t], 2) ELSE v_words[t - 1] || v_words[t] END;
        END IF;
    END LOOP;
    IF COALESCE(pg_catalog.array_length(v_tokens, 1), 0) = 0 THEN RETURN NULL; END IF;
    FOR t IN 1 .. pg_catalog.array_length(v_tokens, 1) LOOP v_lengths := v_lengths || pg_catalog.char_length(v_tokens[t]); END LOOP;
    FOR q IN 1 .. pg_catalog.array_length(p_query, 1) LOOP
        v_entry := pg_catalog.string_to_array(p_query[q], ' ');
        v_total := 0;
        FOR w IN 1 .. pg_catalog.array_length(v_entry, 1) LOOP
            v_max := pg_catalog.left(v_entry[w], 1)::integer;
            v_first := pg_catalog.substr(v_entry[w], 3, 1) = 'f';
            v_word := pg_catalog.substr(v_entry[w], 5);
            v_word_best := v_max + 1;
            v_len := pg_catalog.char_length(v_word);
            FOR t IN 1 .. pg_catalog.array_length(v_tokens, 1) LOOP
                -- Too long or too short to be close (the edit count would say the same, at a higher cost).
                CONTINUE WHEN v_lengths[t] < v_len - v_max OR (w < pg_catalog.array_length(v_entry, 1) AND v_lengths[t] > v_len + v_max);
                -- With 3 letters the first letter must be the same.
                CONTINUE WHEN v_first AND pg_catalog.left(v_word, 1) <> pg_catalog.left(v_tokens[t], 1);
                v_word_best := LEAST(v_word_best, utils.similar_name_edits(v_word, v_tokens[t], v_word_best - 1,
                    w = pg_catalog.array_length(v_entry, 1)));
                EXIT WHEN v_word_best = 0;
            END LOOP;
            IF v_word_best > v_max THEN v_total := NULL; EXIT; END IF;
            v_total := v_total + v_word_best;
        END LOOP;
        IF v_total IS NOT NULL THEN v_best := LEAST(COALESCE(v_best, v_total), v_total); END IF;
    END LOOP;
    RETURN v_best;
END;
$$;

-- The rule on two texts: the differences between a searched text and a name, or NULL when the name is not similar. The caller decides
-- whether the text is long enough and whether an exact match exists; this compares the two only, so the rule can be tested on a list of names.
CREATE FUNCTION utils.similar_name_differences(p_search text, p_name text) RETURNS integer
    LANGUAGE sql IMMUTABLE PARALLEL SAFE
    SET search_path TO ''
    AS $$
    SELECT utils.similar_name_match(utils.similar_name_query(p_search), p_name);
$$;

CREATE FUNCTION public.search_similar_customers(p_search_query text, p_limit integer DEFAULT 5, p_include_inactive boolean DEFAULT false) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
    AS $$
DECLARE
    v_result jsonb;
    v_form text := utils.similar_name_form(p_search_query);
    v_first text;
    v_query text[] := utils.similar_name_query(p_search_query);
    v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 5), 0), 5);
    -- As search_customers: deactivated customers only for administrators, supervisors and staff; soft-deleted never.
    v_inactive boolean := COALESCE(p_include_inactive, false)
                          AND warehouse_security.active_role() IN ('admin', 'supervisor', 'staff');
BEGIN
  PERFORM warehouse_security.authorize_rpc('search_similar_customers',jsonb_build_object());
    -- At least 3 letters or digits, and at least one letter: a number never gets similar names.
    IF v_limit = 0 OR char_length(replace(v_form, ' ', '')) < 3 OR v_form !~ '[^0-9 ]' THEN
        RETURN utils.success_response('[]'::jsonb);
    END IF;
    -- Only when the exact search answers nothing for this caller.
    IF jsonb_array_length(COALESCE(public.search_customers(p_search_query, 1, p_include_inactive)->'data', '[]'::jsonb)) > 0 THEN
        RETURN utils.success_response('[]'::jsonb);
    END IF;
    v_first := utils.similar_name_sound(split_part(v_form, ' ', 1));

    SELECT COALESCE(
        jsonb_agg(sub.customer_row ORDER BY sub.differences, sub.starts, sub.name, sub.id),
        '[]'::jsonb
    ) INTO v_result
    FROM (
        SELECT jsonb_build_object(
            'id', c.id,
            'name', c.name,
            'mobile', c.mobile,
            'city', c.city,
            'email', c.email,
            'address', c.address,
            'active', c.active,
            'deleted', c.deleted_at IS NOT NULL
        ) AS customer_row,
        c.name, c.id, s.differences,
        CASE WHEN starts_with(utils.similar_name_sound(utils.similar_name_form(c.name)), v_first) THEN 0 ELSE 1 END AS starts
        FROM customers c,
        LATERAL (SELECT utils.similar_name_match(v_query, c.name) AS differences) s
        WHERE (CASE WHEN v_inactive THEN c.deleted_at IS NULL
                    ELSE c.active = true AND c.deleted_at IS NULL AND c.id = ANY(user_accessible_customers()) END)
          AND s.differences IS NOT NULL
        ORDER BY s.differences, starts, c.name, c.id
        LIMIT v_limit
    ) sub;

    RETURN utils.success_response(v_result);
END;
$$;

ALTER FUNCTION utils.similar_name_form(text) OWNER TO supabase_admin;
ALTER FUNCTION utils.similar_name_sound(text) OWNER TO supabase_admin;
ALTER FUNCTION utils.similar_name_edits(text, text, integer, boolean) OWNER TO supabase_admin;
ALTER FUNCTION utils.similar_name_query(text) OWNER TO supabase_admin;
ALTER FUNCTION utils.similar_name_match(text[], text) OWNER TO supabase_admin;
ALTER FUNCTION utils.similar_name_differences(text, text) OWNER TO supabase_admin;
ALTER FUNCTION public.search_similar_customers(text, integer, boolean) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION utils.similar_name_form(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION utils.similar_name_sound(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION utils.similar_name_edits(text, text, integer, boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION utils.similar_name_query(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION utils.similar_name_match(text[], text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION utils.similar_name_differences(text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.search_similar_customers(text, integer, boolean) FROM PUBLIC, anon, authenticated;
GRANT ALL ON FUNCTION public.search_similar_customers(text, integer, boolean) TO service_role;
GRANT ALL ON FUNCTION public.search_similar_customers(text, integer, boolean) TO authenticated;

COMMENT ON FUNCTION public.search_similar_customers(text, integer, boolean) IS
  'Up to 5 customers with names similar to the searched text, only when search_customers finds none (WH-647). Same callers and customers as search_customers.';
