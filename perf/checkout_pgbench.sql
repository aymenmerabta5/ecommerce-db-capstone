\set cid random(1, 10000)
\set pid random(1, 100000)
CALL shop.sp_place_order(:cid::bigint, jsonb_build_array(jsonb_build_object('product_id', :pid, 'qty', 1)), NULL);
