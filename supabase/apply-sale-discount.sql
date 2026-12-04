-- Run once in Supabase SQL Editor to enable secure online-sale discounts.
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

REVOKE ALL ON FUNCTION public.record_sale_with_discount(uuid, uuid, text, bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.record_sale_with_discount(uuid, uuid, text, bigint) FROM anon;
GRANT EXECUTE ON FUNCTION public.record_sale_with_discount(uuid, uuid, text, bigint) TO authenticated;

DROP FUNCTION IF EXISTS public.apply_sale_discount(uuid, uuid, uuid, bigint);

NOTIFY pgrst, 'reload schema';
