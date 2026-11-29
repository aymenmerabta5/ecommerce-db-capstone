-- ===========================================================================
-- 04_seed_reference.sql - hand-written reference data + scaled entities
--   categories : 108
--   customers  : 10,000
--   products   : 100,000
--   inventory  : 100,000
-- ===========================================================================

\set ON_ERROR_STOP on
\timing on
SELECT setseed(0.42);

BEGIN;
SET search_path = shop, public;

-- ---------------------------------------------------------------------------
-- Categories: 12 top-level + 8 sub-categories each
-- ---------------------------------------------------------------------------
INSERT INTO shop.category (category_id, name, parent_id) VALUES
    (1,  'Electronics',       NULL),
    (2,  'Computers',         NULL),
    (3,  'Phones & Tablets',  NULL),
    (4,  'Audio & Video',     NULL),
    (5,  'Home & Kitchen',    NULL),
    (6,  'Fashion',           NULL),
    (7,  'Sports & Outdoors', NULL),
    (8,  'Books & Stationery',NULL),
    (9,  'Toys & Games',      NULL),
    (10, 'Beauty & Health',   NULL),
    (11, 'Automotive',        NULL),
    (12, 'Office Supplies',   NULL);

INSERT INTO shop.category (category_id, name, parent_id)
SELECT (12 + row_number() OVER (ORDER BY t.id, s.name))::int,
       t.name || ' - ' || s.name,
       t.id
FROM (VALUES
        (1,'Electronics'), (2,'Computers'), (3,'Phones & Tablets'),
        (4,'Audio & Video'), (5,'Home & Kitchen'), (6,'Fashion'),
        (7,'Sports & Outdoors'), (8,'Books & Stationery'), (9,'Toys & Games'),
        (10,'Beauty & Health'), (11,'Automotive'), (12,'Office Supplies')
     ) AS t(id, name)
CROSS JOIN (VALUES
        ('Accessories'), ('Deals'), ('New Arrivals'), ('Premium'),
        ('Budget'), ('Gifts'), ('Seasonal'), ('Clearance')
     ) AS s(name);

-- ---------------------------------------------------------------------------
-- Customers
-- ---------------------------------------------------------------------------
INSERT INTO shop.customer (customer_id, email, full_name, phone, ship_address, created_at, is_active)
SELECT g,
       'user' || g || '@example.dz',
       (ARRAY['Amine','Sara','Yacine','Nadia','Karim','Lina','Sofiane','Meriem',
              'Bilal','Aya','Riad','Imene','Walid','Chaima','Anis','Rania',
              'Hichem','Selma','Adel','Nour'])[1 + (g % 20)]
       || ' ' ||
       (ARRAY['Benali','Haddad','Bouzid','Mansouri','Cherif','Boudiaf','Khelifi',
              'Saadi','Meziane','Hamdi','Belkacem','Zerrouki','Boukhalfa','Larbi',
              'Ait Ali','Bensalem','Guerroui','Toumi','Ferhat','Brahimi'])[1 + (g % 20)],
       '+2135' || lpad(((10000000 + g) % 100000000)::text, 8, '0'),
       ROW('Rue ' || (1 + g % 200) || ', No ' || g,
           (ARRAY['Constantine','Alger','Oran','Annaba','Setif','Batna','Tlemcen','Bejaia'])[1 + (g % 8)],
           lpad((25000 + g % 1000)::text, 5, '0'),
           'DZ')::shop.address_t,
       now() - (random() * 1000) * interval '1 day',
       (g % 50) <> 0
FROM generate_series(1, 10000) AS g;

-- ---------------------------------------------------------------------------
-- Products
-- ---------------------------------------------------------------------------
INSERT INTO shop.product (product_id, sku, name, category_id, price, tags, attrs)
SELECT g,
       'SKU-' || lpad(g::text, 6, '0'),
       (ARRAY['Aero','Nova','Pulse','Terra','Vertex','Lumen','Atlas','Orbit'])[1 + (g % 8)]
       || ' ' ||
       (ARRAY['Speaker','Keyboard','Backpack','Lamp','Watch','Camera','Chair',
              'Bottle','Headset','Charger'])[1 + (g % 10)]
       || ' ' ||
       (ARRAY['Pro','Max','Lite','Plus','Mini','Ultra'])[1 + (g % 6)],
       1 + (g % 108),
       round((5 + random() * 995)::numeric, 2),
       ARRAY[
           (ARRAY['wireless','bluetooth','usb-c','gaming','eco','collectible',
                  'limited','smart','pro','budget'])[1 + (g % 10)],
           (ARRAY['electronics','audio','home','office','outdoor','fitness',
                  'travel','kitchen'])[1 + (g % 8)]
       ] || CASE WHEN g % 3 = 0 THEN ARRAY['sale'] ELSE ARRAY[]::text[] END,
       jsonb_build_object(
           'color', (ARRAY['black','white','blue','red','green'])[1 + (g % 5)],
           'warranty_months', (ARRAY[6,12,24,36])[1 + (g % 4)],
           'weight_kg', round((random() * 20)::numeric, 2)
       )
FROM generate_series(1, 100000) AS g;

-- ---------------------------------------------------------------------------
-- Initial stock
-- ---------------------------------------------------------------------------
INSERT INTO shop.inventory (product_id, qty_on_hand)
SELECT product_id, (random() * 5000)::int
FROM shop.product;

COMMIT;

ANALYZE shop.category;
ANALYZE shop.customer;
ANALYZE shop.product;
ANALYZE shop.inventory;

SELECT 'category' AS table_name, count(*) FROM shop.category
UNION ALL SELECT 'customer', count(*) FROM shop.customer
UNION ALL SELECT 'product',  count(*) FROM shop.product
UNION ALL SELECT 'inventory',count(*) FROM shop.inventory;
