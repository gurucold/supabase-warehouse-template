-- Migration 283: the GRN list's smart search (topic "smart_search", WH-652), and the first-letter rule of similar names.
--
-- 1. The first letter of a typed word of 3 or 4 letters (design smart-search-grn-list, section 3; replaces migration 282's rule, and so
--    also serves the customer pickers' search_similar_customers, which does not change itself). utils.similar_name_query now marks a
--    word "h" (3 letters), "m" (4 letters) or "-" (other lengths). When the first letters of a typed word and a name word differ:
--      * "m": close, with 1 difference, only when one word without its first letter is the other ("Hari" finds "Ari", not "Gari");
--      * "h": only a leading h missing from what was typed ("Umi" finds "Humi", not "Bumi"); a typed h is never dropped, so nothing
--        is looked for by 2 letters ("Hon" does not find "On");
--    the last typed word may still be the beginning of a longer word ("Hari" finds "Ariston"). From 5 letters the first letter is an
--    ordinary letter. utils.similar_name_query and utils.similar_name_match are replaced with the same signatures and attributes.
-- 2. public.search_grn_names: the names the GRN list offers, never the GRNs. It takes no list filter and never reads the list; the exact
--    GRN searches do not change. Two modes:
--      * correct (the list asked after its exact search found nothing): a word with a digit is never compared or replaced; nothing
--        under 3 letters together; nothing unless a typed word is in no name the caller may see. Then the compared words together
--        against whole names; when nothing is close, each unknown word alone. outcome one (one close name, or exactly one with no
--        difference; with several unknown words, each so), several (at most 5, fewest differences, then names that begin with the
--        typed words, then by name) or none; corrected_search only for one.
--      * suggest (the dropdown): nothing under 2 characters or with a digit. Names that hold every typed word (all_words); else the
--        names close to the whole text (similar) followed by the names that hold the last word (last_word) in the places left; else the
--        names close to the words no name holds (similar). At most 5, at least 2 of each kind when both have names; within a group
--        names that begin with the typed words first, then by name. Excluded customers and items are never offered.
--    Each name: kind (customer | item), id, name, detail (city | packaging), replaces (the typed words, as typed, a tap removes); in
--    suggest also its tier.
--    Which names: administrators, supervisors and staff every active, not deleted customer and every active item; a customer account
--    its own active, not deleted customers (none when it has only one) and only the active items with a line in a GRN of those
--    customers that is not deleted. Every other role, and a service call, none. A deactivated account is refused by authorize_rpc.
-- 3. Limits (both reads): a text over 120 characters or 8 words (as typed or as compared), the exact searches' limits, gets no name at
--    all, before any work; it is not shortened. search_grn_names also answers nothing for more than 100 excluded ids of a kind.
--    search_similar_customers (migration 281) is restated for this, otherwise unchanged.
-- Neither the searched text nor a name is ever logged or raised. No extension is used.

CREATE OR REPLACE FUNCTION utils.similar_name_query(p_search text) RETURNS text[]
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
    v_max integer;
    v_join integer;
    w integer;
BEGIN
    -- Over 8 words (utils.similar_name_over_limit) nothing is similar: the readings grow with the words.
    IF v_count = 0 OR v_typed[1] = '' OR v_count > 8 THEN RETURN v_result; END IF;
    FOR v_join IN 0 .. v_count - 1 LOOP
        v_entry := ARRAY[]::text[];
        FOR w IN 1 .. v_count LOOP
            CONTINUE WHEN v_join > 0 AND w = v_join + 1;
            v_len := pg_catalog.char_length(v_typed[w]);
            IF w = v_join THEN
                -- Two typed words read as one: no more differences than the shorter of the two allows, and the first letter as the
                -- first word's ("hari pot" is not "Gari Motwen", nor "Hari Traders" by dropping "po").
                v_word := v_typed[w] || v_typed[w + 1];
                v_max := LEAST(pg_catalog.char_length(v_typed[w]), pg_catalog.char_length(v_typed[w + 1]));
            ELSE
                v_word := v_typed[w];
                v_max := v_len;
            END IF;
            v_entry := v_entry || (CASE WHEN v_max < 3 THEN '0' WHEN v_max <= 6 THEN '1' ELSE '2' END
                || CASE v_len WHEN 3 THEN ':h:' WHEN 4 THEN ':m:' ELSE ':-:' END || utils.similar_name_sound(v_word));
        END LOOP;
        v_result := v_result || pg_catalog.array_to_string(v_entry, ' ');
    END LOOP;
    RETURN v_result;
END;
$$;

-- The words a name is compared by, prepared once per name: the sound forms of its words and of each two neighbouring words joined
-- (Ram Dev is also Ramdev; a letter doubled across the join counts once, as within a word), separated by spaces.
CREATE FUNCTION utils.similar_name_tokens(p_name text) RETURNS text
    LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE
    SET search_path TO ''
    AS $$
DECLARE
    -- The sound form of the whole name: the rules work within a word, so its words are the sound forms of the name's words.
    v_words text[] := pg_catalog.string_to_array(utils.similar_name_sound(utils.similar_name_form(p_name)), ' ');
    v_tokens text[] := ARRAY[]::text[];
    t integer;
BEGIN
    FOR t IN 1 .. COALESCE(pg_catalog.array_length(v_words, 1), 0) LOOP
        CONTINUE WHEN v_words[t] = '';
        v_tokens := v_tokens || v_words[t];
        IF t > 1 AND v_words[t - 1] <> '' THEN
            v_tokens := v_tokens || CASE WHEN pg_catalog.right(v_words[t - 1], 1) = pg_catalog.left(v_words[t], 1) AND v_words[t] ~ '^[a-z]'
                                         THEN v_words[t - 1] || pg_catalog.substr(v_words[t], 2) ELSE v_words[t - 1] || v_words[t] END;
        END IF;
    END LOOP;
    RETURN pg_catalog.array_to_string(v_tokens, ' ');
END;
$$;

-- How many differences make a name similar to a prepared search (utils.similar_name_query), or NULL when it is not similar, from the
-- name's prepared words (utils.similar_name_tokens): every typed word needs a close word of the name, in any order; the last typed word
-- may be the beginning of a longer one; the fewest differences of all the ways of reading the search.
CREATE FUNCTION utils.similar_name_match_tokens(p_query text[], p_tokens text) RETURNS integer
    LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE
    SET search_path TO ''
    AS $$
DECLARE
    v_tokens text[] := pg_catalog.string_to_array(COALESCE(p_tokens, ''), ' ');
    v_lengths integer[] := ARRAY[]::integer[];
    v_len integer;
    v_entry text[];
    v_word text;
    v_flag text;
    v_last boolean;
    v_best integer;
    v_total integer;
    v_word_best integer;
    v_max integer;
    q integer;
    w integer;
    t integer;
BEGIN
    IF COALESCE(pg_catalog.array_length(p_query, 1), 0) = 0 OR COALESCE(v_tokens[1], '') = '' THEN RETURN NULL; END IF;
    FOR t IN 1 .. pg_catalog.array_length(v_tokens, 1) LOOP v_lengths := v_lengths || pg_catalog.char_length(v_tokens[t]); END LOOP;
    FOR q IN 1 .. pg_catalog.array_length(p_query, 1) LOOP
        v_entry := pg_catalog.string_to_array(p_query[q], ' ');
        v_total := 0;
        FOR w IN 1 .. pg_catalog.array_length(v_entry, 1) LOOP
            v_max := pg_catalog.left(v_entry[w], 1)::integer;
            v_flag := pg_catalog.substr(v_entry[w], 3, 1);
            v_word := pg_catalog.substr(v_entry[w], 5);
            v_word_best := v_max + 1;
            v_len := pg_catalog.char_length(v_word);
            v_last := w = pg_catalog.array_length(v_entry, 1);
            FOR t IN 1 .. pg_catalog.array_length(v_tokens, 1) LOOP
                -- Too long or too short to be close (the edit count would say the same, at a higher cost).
                CONTINUE WHEN v_lengths[t] < v_len - v_max OR (NOT v_last AND v_lengths[t] > v_len + v_max);
                -- 3 and 4 letters (and "f", migration 282's mark): a different first letter is never one wrong letter.
                IF v_flag IN ('f', 'h', 'm') AND pg_catalog.left(v_word, 1) <> pg_catalog.left(v_tokens[t], 1) THEN
                    -- The first letter may be missing or extra: one word without its first letter is the other (the last typed
                    -- word: the beginning of it); with 3 letters only a leading h missing from what was typed.
                    IF v_flag <> 'f' AND v_max >= 1 AND v_len >= 3 AND (
                        ((CASE WHEN v_last THEN pg_catalog.starts_with(v_tokens[t], pg_catalog.substr(v_word, 2))
                               ELSE pg_catalog.substr(v_word, 2) = v_tokens[t] END)
                         AND v_flag = 'm')
                        OR ((CASE WHEN v_last THEN pg_catalog.starts_with(pg_catalog.substr(v_tokens[t], 2), v_word)
                                  ELSE pg_catalog.substr(v_tokens[t], 2) = v_word END)
                         AND (v_flag = 'm' OR pg_catalog.left(v_tokens[t], 1) = 'h'))) THEN
                        v_word_best := LEAST(v_word_best, 1);
                    END IF;
                    CONTINUE;
                END IF;
                v_word_best := LEAST(v_word_best, utils.similar_name_edits(v_word, v_tokens[t], v_word_best - 1, v_last));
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

-- Same signature and attributes as migration 281: the name's words prepared, then compared.
CREATE OR REPLACE FUNCTION utils.similar_name_match(p_query text[], p_name text) RETURNS integer
    LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE
    SET search_path TO ''
    AS $$
BEGIN
    RETURN utils.similar_name_match_tokens(p_query, utils.similar_name_tokens(p_name));
END;
$$;

-- The names close to each of several searched texts: for each text (its place in p_probes) the names (their place in p_tokens, each
-- name's utils.similar_name_tokens) that are similar, with the differences; a name whose p_skip is true is left out.
CREATE FUNCTION utils.similar_name_hits(p_probes text[], p_tokens text[], p_skip boolean[])
    RETURNS TABLE(probe integer, ord integer, differences integer)
    LANGUAGE sql IMMUTABLE PARALLEL SAFE
    SET search_path TO ''
    AS $$
    WITH q AS MATERIALIZED (
        SELECT p.i::integer AS i, utils.similar_name_query(p.t) AS q FROM pg_catalog.unnest(p_probes) WITH ORDINALITY p(t, i))
    SELECT q.i, n.j::integer, s.d
    FROM q
    CROSS JOIN ROWS FROM (pg_catalog.unnest(p_tokens), pg_catalog.unnest(p_skip)) WITH ORDINALITY n(tokens, skip, j)
    CROSS JOIN LATERAL (SELECT utils.similar_name_match_tokens(q.q, n.tokens) AS d) s
    WHERE n.skip IS NOT TRUE AND s.d IS NOT NULL;
$$;

-- A searched text too long to compare: over 120 characters, or over 8 words as typed or as compared (punctuation splits words), the
-- limits of the exact searches (warehouse_security.search_terms). Such a text gets no similar name; it is not shortened.
CREATE FUNCTION utils.similar_name_over_limit(p_search text) RETURNS boolean
    LANGUAGE sql IMMUTABLE PARALLEL SAFE
    SET search_path TO ''
    AS $$
    SELECT pg_catalog.char_length(COALESCE(p_search, '')) > 120
        OR COALESCE(pg_catalog.array_length(pg_catalog.regexp_split_to_array(pg_catalog.btrim(COALESCE(p_search, '')), '\s+'), 1), 0) > 8
        OR COALESCE(pg_catalog.array_length(pg_catalog.string_to_array(utils.similar_name_form(p_search), ' '), 1), 0) > 8;
$$;

-- search_similar_customers (migration 281) as it was, with one addition: a text over the search limits (utils.similar_name_over_limit)
-- answers [] before any work. Same signature, guard, attributes and grants.
CREATE OR REPLACE FUNCTION public.search_similar_customers(p_search_query text, p_limit integer DEFAULT 5, p_include_inactive boolean DEFAULT false) RETURNS jsonb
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
    -- Migration 283: a text over the search limits gets no similar name, before any work.
    IF utils.similar_name_over_limit(p_search_query) THEN
        RETURN utils.success_response('[]'::jsonb);
    END IF;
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

CREATE FUNCTION public.search_grn_names(p_search text, p_mode text DEFAULT 'correct', p_limit integer DEFAULT 5,
        p_exclude_customer_ids uuid[] DEFAULT NULL, p_exclude_item_ids uuid[] DEFAULT NULL) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
    AS $$
DECLARE
    v_mode text := COALESCE(p_mode, 'correct');
    v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 5), 0), 5);
    v_none jsonb;
    v_role text;
    v_scope uuid[];
    -- The typed words as typed (split at white space), their compared forms ('' for punctuation only), and the places of the words
    -- that are compared: a form with no digit.
    v_raw text[];
    v_form text[];
    v_words integer[];
    v_digit boolean;
    v_text text;
    v_typed text;
    v_letters integer;
    v_all_raw jsonb;
    -- The names the caller may see, one place each: kind, id, name, detail, compared form, excluded from the answer.
    n_kind text[];
    n_id uuid[];
    n_name text[];
    n_detail text[];
    n_form text[];
    n_tokens text[];
    n_skip boolean[];
    v_unknown integer[];
    v_ords integer[];
    v_diffs integer[];
    v_pick integer[];
    v_list jsonb;
    v_names jsonb;
    v_reserve integer;
    v_corrected text;
    v_w integer;
BEGIN
    PERFORM warehouse_security.authorize_rpc('search_grn_names', '{}'::jsonb);
    IF v_mode NOT IN ('correct', 'suggest') THEN
        RAISE EXCEPTION 'Unknown search mode' USING ERRCODE = '22023';
    END IF;
    v_none := CASE v_mode WHEN 'correct'
        THEN jsonb_build_object('outcome', 'none', 'typed', NULL, 'corrected_search', NULL, 'names', '[]'::jsonb)
        ELSE jsonb_build_object('tier', NULL, 'names', '[]'::jsonb) END;
    -- Before any work: a text over the search limits, or more than 100 excluded ids of a kind (a filter holds a few), gets nothing.
    IF utils.similar_name_over_limit(p_search) OR COALESCE(cardinality(p_exclude_customer_ids), 0) > 100
       OR COALESCE(cardinality(p_exclude_item_ids), 0) > 100 THEN
        RETURN utils.success_response(v_none);
    END IF;

    SELECT COALESCE(array_agg(t.word ORDER BY t.i), '{}'), COALESCE(array_agg(utils.similar_name_form(t.word) ORDER BY t.i), '{}')
      INTO v_raw, v_form
      FROM regexp_split_to_table(COALESCE(p_search, ''), '\s+') WITH ORDINALITY t(word, i)
     WHERE t.word <> '';
    v_words := ARRAY(SELECT x.i FROM generate_subscripts(v_form, 1) x(i) WHERE v_form[x.i] <> '' AND v_form[x.i] !~ '[0-9]' ORDER BY x.i);
    v_digit := EXISTS (SELECT 1 FROM unnest(v_form) f WHERE f ~ '[0-9]');
    SELECT string_agg(v_form[x.i], ' ' ORDER BY x.i), string_agg(v_raw[x.i], ' ' ORDER BY x.i), jsonb_agg(v_raw[x.i] ORDER BY x.i)
      INTO v_text, v_typed, v_all_raw FROM unnest(v_words) x(i);
    v_letters := char_length(replace(COALESCE(v_text, ''), ' ', ''));
    IF v_limit = 0 OR (v_mode = 'correct' AND v_letters < 3) OR (v_mode = 'suggest' AND (v_digit OR v_letters < 2)) THEN
        RETURN utils.success_response(v_none);
    END IF;

    -- The names: as the list's Customer and Item filters for the warehouse; a customer account only its own.
    v_role := warehouse_security.active_role();
    IF v_role = 'customer' THEN
        v_scope := ARRAY(SELECT c.id FROM customers c
                         WHERE c.id = ANY(user_accessible_customers()) AND c.active AND c.deleted_at IS NULL);
    END IF;
    SELECT array_agg(v.kind ORDER BY v.kind, v.id), array_agg(v.id ORDER BY v.kind, v.id), array_agg(v.name ORDER BY v.kind, v.id),
           array_agg(v.detail ORDER BY v.kind, v.id), array_agg(utils.similar_name_form(v.name) ORDER BY v.kind, v.id),
           array_agg(v.skip ORDER BY v.kind, v.id)
      INTO n_kind, n_id, n_name, n_detail, n_form, n_skip
      FROM (
        SELECT 'customer'::text AS kind, c.id, c.name::text AS name, c.city::text AS detail,
               COALESCE(c.id = ANY(p_exclude_customer_ids), false) AS skip
          FROM customers c
         WHERE c.active AND c.deleted_at IS NULL
           AND (v_role IN ('admin', 'supervisor', 'staff')
                OR (v_role = 'customer' AND cardinality(v_scope) > 1 AND c.id = ANY(v_scope)))
        UNION ALL
        SELECT 'item'::text, i.id, i.name::text, i.packaging::text, COALESCE(i.id = ANY(p_exclude_item_ids), false)
          FROM items i
         WHERE i.active IS TRUE
           AND (v_role IN ('admin', 'supervisor', 'staff')
                OR (v_role = 'customer' AND i.id IN (SELECT t.item_id FROM goodsreceived g JOIN goodsreceived_trl t ON t.gr_id = g.id
                                                     WHERE g.customer_id = ANY(v_scope) AND g.deleted_at IS NULL)))
      ) v;
    IF n_id IS NULL THEN
        RETURN utils.success_response(v_none);
    END IF;
    -- The compared words that are in no name the caller may see.
    v_unknown := ARRAY(SELECT x.i FROM unnest(v_words) x(i)
                       WHERE NOT EXISTS (SELECT 1 FROM unnest(n_form) f WHERE strpos(f, v_form[x.i]) > 0) ORDER BY x.i);

    IF v_mode = 'correct' THEN
        -- Every word is in some name: nothing is corrected, also when no single name holds them all.
        IF cardinality(v_unknown) = 0 THEN
            RETURN utils.success_response(v_none);
        END IF;
        -- 1. The compared words together against whole names.
        IF n_tokens IS NULL THEN n_tokens := ARRAY(SELECT utils.similar_name_tokens(u.x) FROM unnest(n_name) WITH ORDINALITY u(x, k) ORDER BY u.k); END IF;
        SELECT array_agg(x.ord ORDER BY x.r), array_agg(x.differences ORDER BY x.r) INTO v_ords, v_diffs
          FROM (SELECT h.ord, h.differences, row_number() OVER (ORDER BY h.differences, starts_with(n_form[h.ord], v_text) DESC,
                       n_name[h.ord], n_id[h.ord]) AS r
                  FROM utils.similar_name_hits(ARRAY[v_text], n_tokens, n_skip) h) x;
        IF v_ords IS NOT NULL THEN
            IF cardinality(v_ords) = 1 OR (SELECT count(*) FROM unnest(v_diffs) d WHERE d = 0) = 1 THEN
                -- The compared words give way to the name, in the place of the first; words with a digit stay where they are.
                SELECT string_agg(CASE WHEN x.i = v_words[1] THEN n_name[v_ords[1]] ELSE v_raw[x.i] END, ' ' ORDER BY x.i)
                  INTO v_corrected FROM generate_subscripts(v_raw, 1) x(i) WHERE x.i = v_words[1] OR NOT x.i = ANY(v_words);
                RETURN utils.success_response(jsonb_build_object('outcome', 'one', 'typed', v_typed, 'corrected_search', v_corrected,
                    'names', jsonb_build_array(jsonb_build_object('kind', n_kind[v_ords[1]], 'id', n_id[v_ords[1]],
                        'name', n_name[v_ords[1]], 'detail', n_detail[v_ords[1]], 'replaces', v_all_raw))));
            END IF;
            SELECT jsonb_agg(jsonb_build_object('kind', n_kind[u.o], 'id', n_id[u.o], 'name', n_name[u.o], 'detail', n_detail[u.o],
                       'replaces', v_all_raw) ORDER BY u.k)
              INTO v_names FROM unnest(v_ords[1:v_limit]) WITH ORDINALITY u(o, k);
            RETURN utils.success_response(jsonb_build_object('outcome', 'several', 'typed', v_typed, 'corrected_search', NULL,
                'names', v_names));
        END IF;
        -- 2. Each unknown word alone ("hari potatos": only "potatos"). A word with no close name: nothing to correct.
        v_list := '[]'::jsonb;
        v_pick := ARRAY[]::integer[];
        IF n_tokens IS NULL THEN n_tokens := ARRAY(SELECT utils.similar_name_tokens(u.x) FROM unnest(n_name) WITH ORDINALITY u(x, k) ORDER BY u.k); END IF;
        FOREACH v_w IN ARRAY v_unknown LOOP
            SELECT array_agg(x.ord ORDER BY x.r), array_agg(x.differences ORDER BY x.r),
                   jsonb_agg(jsonb_build_object('j', x.ord, 'd', x.differences, 's', x.s, 'w', v_w))
              INTO v_ords, v_diffs, v_names
              FROM (SELECT h.ord, h.differences, CASE WHEN starts_with(n_form[h.ord], v_form[v_w]) THEN 0 ELSE 1 END AS s,
                           row_number() OVER (ORDER BY h.differences, starts_with(n_form[h.ord], v_form[v_w]) DESC,
                                              n_name[h.ord], n_id[h.ord]) AS r
                      FROM utils.similar_name_hits(ARRAY[v_form[v_w]], n_tokens, n_skip) h) x;
            IF v_ords IS NULL THEN
                RETURN utils.success_response(v_none);
            END IF;
            v_pick := v_pick || CASE WHEN cardinality(v_ords) = 1 OR (SELECT count(*) FROM unnest(v_diffs) d WHERE d = 0) = 1
                                     THEN v_ords[1] ELSE 0 END;
            v_list := v_list || v_names;
        END LOOP;
        SELECT string_agg(v_raw[x.i], ' ' ORDER BY x.i) INTO v_typed FROM unnest(v_unknown) x(i);
        IF 0 <> ALL(v_pick) THEN
            SELECT string_agg(COALESCE(n_name[v_pick[p.k]], v_raw[x.i]), ' ' ORDER BY x.i) INTO v_corrected
              FROM generate_subscripts(v_raw, 1) x(i) LEFT JOIN unnest(v_unknown) WITH ORDINALITY p(u, k) ON p.u = x.i;
            SELECT jsonb_agg(jsonb_build_object('kind', n_kind[y.o], 'id', n_id[y.o], 'name', n_name[y.o], 'detail', n_detail[y.o],
                       'replaces', y.replaces) ORDER BY y.first)
              INTO v_names
              FROM (SELECT v_pick[p.k] AS o, min(p.k) AS first, jsonb_agg(v_raw[p.u] ORDER BY p.k) AS replaces
                      FROM unnest(v_unknown) WITH ORDINALITY p(u, k) GROUP BY v_pick[p.k]) y;
            RETURN utils.success_response(jsonb_build_object('outcome', 'one', 'typed', v_typed, 'corrected_search', v_corrected,
                'names', v_names));
        END IF;
        SELECT jsonb_agg(jsonb_build_object('kind', n_kind[y.j], 'id', n_id[y.j], 'name', n_name[y.j], 'detail', n_detail[y.j],
                   'replaces', jsonb_build_array(v_raw[y.w])) ORDER BY y.d, y.s, n_name[y.j], n_id[y.j])
          INTO v_names
          FROM (SELECT z.* FROM (SELECT DISTINCT ON (e.j) e.j, e.d, e.s, e.w
                                   FROM (SELECT (o->>'j')::integer AS j, (o->>'d')::integer AS d, (o->>'s')::integer AS s,
                                                (o->>'w')::integer AS w FROM jsonb_array_elements(v_list) o) e
                                  ORDER BY e.j, e.d, e.w) z
                 ORDER BY z.d, z.s, n_name[z.j], n_id[z.j] LIMIT v_limit) y;
        RETURN utils.success_response(jsonb_build_object('outcome', 'several', 'typed', v_typed, 'corrected_search', NULL,
            'names', v_names));
    END IF;

    -- suggest: each entry of v_list is {j: the name's place, g: its group, r: its place in the group, tier, replaces}.
    -- a. The names that hold every typed word.
    SELECT jsonb_agg(jsonb_build_object('j', x.j, 'g', 1, 'r', x.r, 'tier', 'all_words', 'replaces', v_all_raw))
      INTO v_list
      FROM (SELECT y.j, row_number() OVER (ORDER BY starts_with(n_form[y.j], v_text) DESC, n_name[y.j], n_id[y.j]) AS r
              FROM generate_subscripts(n_id, 1) y(j)
             WHERE NOT n_skip[y.j] AND NOT EXISTS (SELECT 1 FROM unnest(v_words) u(i) WHERE strpos(n_form[y.j], v_form[u.i]) = 0)) x;
    IF v_list IS NULL THEN
        -- b. The names close to the whole text (from 3 letters), then the names that hold the last word.
        v_list := '[]'::jsonb;
        IF v_letters >= 3 THEN
            IF n_tokens IS NULL THEN n_tokens := ARRAY(SELECT utils.similar_name_tokens(u.x) FROM unnest(n_name) WITH ORDINALITY u(x, k) ORDER BY u.k); END IF;
            SELECT COALESCE(jsonb_agg(jsonb_build_object('j', x.ord, 'g', 1, 'r', x.r, 'tier', 'similar', 'replaces', v_all_raw)), '[]')
              INTO v_list
              FROM (SELECT h.ord, row_number() OVER (ORDER BY starts_with(n_form[h.ord], v_text) DESC, n_name[h.ord], n_id[h.ord]) AS r
                      FROM utils.similar_name_hits(ARRAY[v_text], n_tokens, n_skip) h) x;
        END IF;
        v_w := v_words[cardinality(v_words)];
        SELECT v_list || COALESCE(jsonb_agg(jsonb_build_object('j', x.j, 'g', 2, 'r', x.r, 'tier', 'last_word',
                   'replaces', jsonb_build_array(v_raw[v_w]))), '[]')
          INTO v_list
          FROM (SELECT y.j, row_number() OVER (ORDER BY starts_with(n_form[y.j], v_form[v_w]) DESC, n_name[y.j], n_id[y.j]) AS r
                  FROM generate_subscripts(n_id, 1) y(j)
                 WHERE NOT n_skip[y.j] AND strpos(n_form[y.j], v_form[v_w]) > 0
                   AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_list) o WHERE (o->>'j')::integer = y.j)) x;
        -- c. Neither: the names close to the words no name holds; a tap removes that word.
        IF jsonb_array_length(v_list) = 0 AND v_letters >= 3 AND cardinality(v_unknown) > 0 THEN
            IF n_tokens IS NULL THEN n_tokens := ARRAY(SELECT utils.similar_name_tokens(u.x) FROM unnest(n_name) WITH ORDINALITY u(x, k) ORDER BY u.k); END IF;
            SELECT COALESCE(jsonb_agg(jsonb_build_object('j', z.ord, 'g', 1, 'r', z.r, 'tier', 'similar',
                       'replaces', jsonb_build_array(v_raw[v_unknown[z.probe]]))), '[]')
              INTO v_list
              FROM (SELECT y.ord, y.probe, row_number() OVER (ORDER BY y.s DESC, n_name[y.ord], n_id[y.ord]) AS r
                      FROM (SELECT DISTINCT ON (h.ord) h.ord, h.probe,
                                   starts_with(n_form[h.ord], v_form[v_unknown[h.probe]]) AS s
                              FROM utils.similar_name_hits(ARRAY(SELECT v_form[u.i] FROM unnest(v_unknown) WITH ORDINALITY u(i, k) ORDER BY u.k),
                                                           n_tokens, n_skip) h
                             ORDER BY h.ord, h.probe) y) z;
        END IF;
    END IF;
    -- At most v_limit names; when both kinds have names, at least 2 of each (or all there are).
    SELECT CASE WHEN count(DISTINCT n_kind[(o->>'j')::integer]) = 2 THEN LEAST(2, v_limit / 2) ELSE 0 END
      INTO v_reserve FROM jsonb_array_elements(v_list) o;
    SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', n_kind[s.j], 'id', n_id[s.j], 'name', n_name[s.j], 'detail', n_detail[s.j],
               'replaces', s.e->'replaces', 'tier', s.e->>'tier') ORDER BY s.g, s.r), '[]')
      INTO v_names
      FROM (SELECT x.* FROM (SELECT o AS e, (o->>'j')::integer AS j, (o->>'g')::integer AS g, (o->>'r')::integer AS r,
                                    row_number() OVER (PARTITION BY n_kind[(o->>'j')::integer]
                                                       ORDER BY (o->>'g')::integer, (o->>'r')::integer) AS rk
                               FROM jsonb_array_elements(v_list) o) x
             ORDER BY (x.rk <= v_reserve) DESC, x.g, x.r LIMIT v_limit) s;
    RETURN utils.success_response(jsonb_build_object('tier', v_names->0->>'tier', 'names', v_names));
END;
$$;

ALTER FUNCTION utils.similar_name_query(text) OWNER TO supabase_admin;
ALTER FUNCTION utils.similar_name_match(text[], text) OWNER TO supabase_admin;
ALTER FUNCTION utils.similar_name_tokens(text) OWNER TO supabase_admin;
ALTER FUNCTION utils.similar_name_match_tokens(text[], text) OWNER TO supabase_admin;
ALTER FUNCTION utils.similar_name_hits(text[], text[], boolean[]) OWNER TO supabase_admin;
ALTER FUNCTION utils.similar_name_over_limit(text) OWNER TO supabase_admin;
ALTER FUNCTION public.search_grn_names(text, text, integer, uuid[], uuid[]) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION utils.similar_name_query(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION utils.similar_name_match(text[], text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION utils.similar_name_tokens(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION utils.similar_name_match_tokens(text[], text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION utils.similar_name_hits(text[], text[], boolean[]) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION utils.similar_name_over_limit(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.search_grn_names(text, text, integer, uuid[], uuid[]) FROM PUBLIC, anon, authenticated;
GRANT ALL ON FUNCTION public.search_grn_names(text, text, integer, uuid[], uuid[]) TO service_role;
GRANT ALL ON FUNCTION public.search_grn_names(text, text, integer, uuid[], uuid[]) TO authenticated;
ALTER FUNCTION public.search_similar_customers(text, integer, boolean) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.search_similar_customers(text, integer, boolean) FROM PUBLIC, anon, authenticated;
GRANT ALL ON FUNCTION public.search_similar_customers(text, integer, boolean) TO service_role;
GRANT ALL ON FUNCTION public.search_similar_customers(text, integer, boolean) TO authenticated;

COMMENT ON FUNCTION public.search_grn_names(text, text, integer, uuid[], uuid[]) IS
  'The GRN list''s close names (correct) and dropdown (suggest), at most 5, only names the caller may see (WH-652). Never the GRNs.';
