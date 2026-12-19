-- Migration 282: similar customer names, the first letter must be the same for typed words of 3 and 4 letters (topic
-- "similar_names_first_letter", WH-647; Design's ruling after migration 281). Before, only a 3-letter word had that rule, so "Hari" found "Ari".
-- Only utils.similar_name_query changes: a word's entry is marked "f" (first letter must match) up to 4 letters instead of at exactly 3.
-- Same signature and attributes as migration 281; owner and grants restated.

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
                || CASE WHEN v_len <= 4 THEN ':f:' ELSE ':-:' END || utils.similar_name_sound(v_word));
        END LOOP;
        v_result := v_result || pg_catalog.array_to_string(v_entry, ' ');
    END LOOP;
    RETURN v_result;
END;
$$;

ALTER FUNCTION utils.similar_name_query(text) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION utils.similar_name_query(text) FROM PUBLIC, anon, authenticated;
