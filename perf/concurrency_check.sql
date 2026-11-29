\echo '--- result ---'
SELECT 'stock_after'   AS metric, qty_on_hand::text AS value
  FROM shop.inventory WHERE product_id = 1
UNION ALL
SELECT 'orders_created', count(*)::text
  FROM shop.orders
 WHERE customer_id = 1
   AND ordered_at > now() - interval '10 minutes'
UNION ALL
SELECT 'units_sold', coalesce(sum(oi.qty), 0)::text
  FROM shop.order_item oi
  JOIN shop.orders o ON o.order_id = oi.order_id
 WHERE oi.product_id = 1
   AND o.customer_id = 1
   AND o.ordered_at > now() - interval '10 minutes'
UNION ALL
SELECT 'audit_delta', coalesce(sum(delta), 0)::text
  FROM shop.stock_movement
 WHERE product_id = 1
ORDER BY 1;
