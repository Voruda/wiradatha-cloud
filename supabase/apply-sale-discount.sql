-- Run in Supabase SQL Editor to enable secure online-sale discounts and undo.
ALTER TABLE public.sale_items
    ADD COLUMN IF NOT EXISTS discount_amount bigint NOT NULL DEFAULT 0
    CHECK (discount_amount >= 0);

CREATE OR REPLACE FUNCTION public.record_sale_with_discount(
    p_business_id uuid,
    p_product_id uuid,
    p_channel text,
    p_discount_amount bigint
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
    v_user_id uuid := auth.uid();
    v_transaction_started_at timestamptz;
    v_product_price bigint;
    v_sale_id uuid;
    v_sale_item_id uuid;
    v_price_at_sale bigint;
    v_existing_discount bigint;
BEGIN
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required'
            USING ERRCODE = '42501';
    END IF;

    IF p_channel <> 'online' THEN
        RAISE EXCEPTION 'Discounted sale channel must be online'
            USING ERRCODE = '22023';
    END IF;

    IF p_discount_amount IS NULL OR p_discount_amount <= 0 THEN
        RAISE EXCEPTION 'Discount amount must be greater than zero'
            USING ERRCODE = '22023';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.memberships AS membership
        WHERE membership.business_id = p_business_id
          AND membership.user_id = v_user_id
    ) THEN
        RAISE EXCEPTION 'User is not a member of this business'
            USING ERRCODE = '42501';
    END IF;

    SELECT product.price
    INTO v_product_price
    FROM public.products AS product
    WHERE product.id = p_product_id
      AND product.business_id = p_business_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Product not found in this business'
            USING ERRCODE = 'P0002';
    END IF;

    IF p_discount_amount >= v_product_price THEN
        RAISE EXCEPTION 'Discount must be less than the sale price'
            USING ERRCODE = '22023';
    END IF;

    v_transaction_started_at := transaction_timestamp();
    PERFORM public.record_sale(p_business_id, p_product_id, p_channel);

    SELECT sale.id
    INTO v_sale_id
    FROM public.sales AS sale
    JOIN public.sale_items AS item
      ON item.sale_id = sale.id
     AND item.business_id = sale.business_id
    WHERE sale.business_id = p_business_id
      AND sale.created_by = v_user_id
      AND sale.channel = p_channel
      AND sale.created_at >= v_transaction_started_at
      AND item.product_id = p_product_id
    ORDER BY sale.created_at DESC
    LIMIT 1;

    IF v_sale_id IS NULL THEN
        RAISE EXCEPTION 'Could not identify the newly recorded sale'
            USING ERRCODE = 'P0002';
    END IF;

    SELECT item.id, item.price_at_sale, item.discount_amount
    INTO v_sale_item_id, v_price_at_sale, v_existing_discount
    FROM public.sale_items AS item
    WHERE item.sale_id = v_sale_id
      AND item.business_id = p_business_id
      AND item.product_id = p_product_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Sale item was not created'
            USING ERRCODE = 'P0002';
    END IF;

    IF v_existing_discount <> 0 OR p_discount_amount >= v_price_at_sale THEN
        RAISE EXCEPTION 'Discount is invalid for this sale item'
            USING ERRCODE = '22023';
    END IF;

    UPDATE public.sale_items
    SET price_at_sale = v_price_at_sale - p_discount_amount,
        discount_amount = p_discount_amount
    WHERE id = v_sale_item_id;

    RETURN v_sale_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.undo_latest_product_sale_internal(
    p_business_id uuid,
    p_product_id uuid,
    p_channel text,
    p_period_start timestamptz,
    p_period_end timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
    v_user_id uuid := auth.uid();
    v_product_name text;
    v_sale_id uuid;
    v_sale_item_id uuid;
    v_quantity integer;
    v_price_at_sale bigint;
    v_discount_amount bigint;
BEGIN
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required'
            USING ERRCODE = '42501';
    END IF;

    IF p_channel IS NULL OR p_channel NOT IN ('online', 'offline') THEN
        RAISE EXCEPTION 'Invalid sale channel'
            USING ERRCODE = '22023';
    END IF;

    IF (p_period_start IS NULL) <> (p_period_end IS NULL)
       OR (p_period_start IS NOT NULL AND p_period_start >= p_period_end) THEN
        RAISE EXCEPTION 'Invalid sale period'
            USING ERRCODE = '22023';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.memberships AS membership
        WHERE membership.business_id = p_business_id
          AND membership.user_id = v_user_id
    ) THEN
        RAISE EXCEPTION 'User is not a member of this business'
            USING ERRCODE = '42501';
    END IF;

    SELECT product.name
    INTO v_product_name
    FROM public.products AS product
    WHERE product.id = p_product_id
      AND product.business_id = p_business_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Product not found in this business'
            USING ERRCODE = 'P0002';
    END IF;

    SELECT sale.id, item.id, item.quantity, item.price_at_sale, item.discount_amount
    INTO v_sale_id, v_sale_item_id, v_quantity, v_price_at_sale, v_discount_amount
    FROM public.sales AS sale
    JOIN public.sale_items AS item
      ON item.sale_id = sale.id
     AND item.business_id = sale.business_id
    WHERE sale.business_id = p_business_id
      AND sale.channel = p_channel
      AND (p_period_start IS NULL OR sale.sold_at >= p_period_start)
      AND (p_period_end IS NULL OR sale.sold_at < p_period_end)
      AND item.product_id = p_product_id
      AND item.business_id = p_business_id
    ORDER BY sale.sold_at DESC, sale.created_at DESC, item.created_at DESC, item.id DESC
    LIMIT 1
    FOR UPDATE OF sale, item;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No sale found for this product and channel'
            USING ERRCODE = 'P0002';
    END IF;

    UPDATE public.products
    SET stock = stock + v_quantity
    WHERE id = p_product_id
      AND business_id = p_business_id;

    DELETE FROM public.stock_movements
    WHERE sale_id = v_sale_id
      AND product_id = p_product_id
      AND business_id = p_business_id
      AND reason = 'sale';

    DELETE FROM public.sale_items
    WHERE id = v_sale_item_id;

    INSERT INTO public.stock_movements (
        business_id,
        product_id,
        sale_id,
        change_qty,
        reason,
        created_by
    )
    VALUES (
        p_business_id,
        p_product_id,
        NULL,
        v_quantity,
        'adjustment',
        v_user_id
    );

    IF NOT EXISTS (
        SELECT 1
        FROM public.sale_items AS item
        WHERE item.sale_id = v_sale_id
          AND item.business_id = p_business_id
    ) THEN
        DELETE FROM public.stock_movements
        WHERE sale_id = v_sale_id
          AND business_id = p_business_id;

        DELETE FROM public.sales
        WHERE id = v_sale_id
          AND business_id = p_business_id;
    END IF;

    RETURN jsonb_build_object(
        'product_name', v_product_name,
        'quantity', v_quantity,
        'net_amount', v_price_at_sale * v_quantity,
        'discount_amount', COALESCE(v_discount_amount, 0) * v_quantity
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.undo_latest_product_sale(
    p_business_id uuid,
    p_product_id uuid,
    p_channel text
)
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
    SELECT public.undo_latest_product_sale_internal(
        p_business_id,
        p_product_id,
        p_channel,
        NULL,
        NULL
    );
$$;

CREATE OR REPLACE FUNCTION public.undo_latest_product_sale(
    p_business_id uuid,
    p_product_id uuid,
    p_channel text,
    p_period_start timestamptz,
    p_period_end timestamptz
)
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
    SELECT public.undo_latest_product_sale_internal(
        p_business_id,
        p_product_id,
        p_channel,
        p_period_start,
        p_period_end
    );
$$;

REVOKE ALL ON FUNCTION public.record_sale_with_discount(uuid, uuid, text, bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.record_sale_with_discount(uuid, uuid, text, bigint) FROM anon;
GRANT EXECUTE ON FUNCTION public.record_sale_with_discount(uuid, uuid, text, bigint) TO authenticated;

REVOKE ALL ON FUNCTION public.undo_latest_product_sale_internal(uuid, uuid, text, timestamptz, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.undo_latest_product_sale_internal(uuid, uuid, text, timestamptz, timestamptz) FROM anon;

REVOKE ALL ON FUNCTION public.undo_latest_product_sale(uuid, uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.undo_latest_product_sale(uuid, uuid, text) FROM anon;
GRANT EXECUTE ON FUNCTION public.undo_latest_product_sale(uuid, uuid, text) TO authenticated;

REVOKE ALL ON FUNCTION public.undo_latest_product_sale(uuid, uuid, text, timestamptz, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.undo_latest_product_sale(uuid, uuid, text, timestamptz, timestamptz) FROM anon;
GRANT EXECUTE ON FUNCTION public.undo_latest_product_sale(uuid, uuid, text, timestamptz, timestamptz) TO authenticated;

DROP FUNCTION IF EXISTS public.apply_sale_discount(uuid, uuid, uuid, bigint);

NOTIFY pgrst, 'reload schema';
