-- Run once in Supabase SQL Editor to enable secure online-sale discounts.
ALTER TABLE public.sale_items
    ADD COLUMN IF NOT EXISTS discount_amount bigint NOT NULL DEFAULT 0
    CHECK (discount_amount >= 0);

CREATE OR REPLACE FUNCTION public.apply_sale_discount(
    p_sale_id uuid,
    p_business_id uuid,
    p_product_id uuid,
    p_discount_amount bigint
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
    v_sale_item_id uuid;
    v_price_at_sale bigint;
    v_existing_discount bigint;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Authentication required'
            USING ERRCODE = '42501';
    END IF;

    IF p_discount_amount IS NULL OR p_discount_amount <= 0 THEN
        RAISE EXCEPTION 'Discount amount must be greater than zero'
            USING ERRCODE = '22023';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.memberships AS membership
        WHERE membership.business_id = p_business_id
          AND membership.user_id = auth.uid()
    ) THEN
        RAISE EXCEPTION 'User is not a member of this business'
            USING ERRCODE = '42501';
    END IF;

    SELECT item.id, item.price_at_sale, item.discount_amount
    INTO v_sale_item_id, v_price_at_sale, v_existing_discount
    FROM public.sale_items AS item
    JOIN public.sales AS sale
      ON sale.id = item.sale_id
     AND sale.business_id = item.business_id
    WHERE item.sale_id = p_sale_id
      AND item.business_id = p_business_id
      AND item.product_id = p_product_id
      AND sale.business_id = p_business_id
      AND sale.channel = 'online'
      AND sale.created_by = auth.uid()
      AND sale.created_at >= now() - interval '5 minutes'
    FOR UPDATE OF item;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Online sale item not found'
            USING ERRCODE = 'P0002';
    END IF;

    IF v_existing_discount <> 0 THEN
        RAISE EXCEPTION 'A discount has already been applied to this sale item'
            USING ERRCODE = '22023';
    END IF;

    IF p_discount_amount >= v_price_at_sale THEN
        RAISE EXCEPTION 'Discount must be less than the sale price'
            USING ERRCODE = '22023';
    END IF;

    UPDATE public.sale_items
    SET price_at_sale = v_price_at_sale - p_discount_amount,
        discount_amount = p_discount_amount
    WHERE id = v_sale_item_id;
END;
$$;

REVOKE ALL ON FUNCTION public.apply_sale_discount(uuid, uuid, uuid, bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.apply_sale_discount(uuid, uuid, uuid, bigint) FROM anon;
GRANT EXECUTE ON FUNCTION public.apply_sale_discount(uuid, uuid, uuid, bigint) TO authenticated;

NOTIFY pgrst, 'reload schema';
