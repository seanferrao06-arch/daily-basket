-- Daily Basket · Supabase / PostgreSQL schema
-- Run in Supabase: SQL Editor > New query > paste > Run. Money is stored as integer paise.
create extension if not exists pgcrypto;

create table categories(id uuid primary key default gen_random_uuid(), name text not null unique, slug text not null unique, sort int default 0);

create table products(
 id uuid primary key default gen_random_uuid(),
 name text not null, slug text not null unique, description text,
 category_id uuid not null references categories(id),
 price_paise int not null check(price_paise>=0),
 original_price_paise int not null check(original_price_paise>=price_paise),
 unit text not null, image_url text,
 art jsonb,                                   -- mascot spec used by the front-end illustrations
 stock_qty int not null default 0 check(stock_qty>=0),
 is_available boolean not null default true, is_featured boolean not null default false,
 popularity int not null default 0, created_at timestamptz not null default now());
create index on products(category_id); create index on products using gin(to_tsvector('simple',name));

create table profiles(id uuid primary key references auth.users on delete cascade, full_name text, phone text, is_admin boolean not null default false, created_at timestamptz default now());
create function handle_new_user() returns trigger language plpgsql security definer set search_path=public as $$
begin insert into profiles(id,full_name) values(new.id,new.raw_user_meta_data->>'full_name'); return new; end $$;
create trigger on_auth_user_created after insert on auth.users for each row execute function handle_new_user();
create function is_admin() returns boolean language sql stable security definer set search_path=public as $$ select coalesce((select is_admin from profiles where id=auth.uid()),false) $$;

create table addresses(id uuid primary key default gen_random_uuid(), user_id uuid not null references auth.users on delete cascade, label text, full_name text not null, phone text not null check(phone ~ '^[6-9][0-9]{9}$'), line1 text not null, city text not null, pincode text not null check(pincode ~ '^[0-9]{6}$'), is_default boolean default false);
create table wishlist(user_id uuid references auth.users on delete cascade, product_id uuid references products on delete cascade, primary key(user_id,product_id));
create table cart_items(user_id uuid references auth.users on delete cascade, product_id uuid references products on delete cascade, qty int not null check(qty>0), primary key(user_id,product_id));

create table orders(
 id uuid primary key default gen_random_uuid(), order_no text unique not null default 'DB'||lpad((floor(random()*9999999))::text,7,'0'),
 user_id uuid not null references auth.users, address jsonb not null, delivery_slot text not null,
 payment_method text not null check(payment_method in('cod','razorpay')),
 payment_status text not null default 'pending' check(payment_status in('pending','paid','failed','refunded')),
 status text not null default 'confirmed' check(status in('confirmed','packed','out_for_delivery','delivered','cancelled')),
 subtotal_paise int not null, delivery_paise int not null, total_paise int not null,
 razorpay_order_id text, razorpay_payment_id text, created_at timestamptz not null default now());
create table order_items(id uuid primary key default gen_random_uuid(), order_id uuid not null references orders on delete cascade, product_id uuid references products, name text not null, unit_price_paise int not null, qty int not null check(qty>0));

-- Row-level security
alter table categories enable row level security; alter table products enable row level security; alter table profiles enable row level security;
alter table addresses enable row level security; alter table wishlist enable row level security; alter table cart_items enable row level security;
alter table orders enable row level security; alter table order_items enable row level security;
create policy "public read categories" on categories for select using(true);
create policy "public read products" on products for select using(true);
create policy "admin manage categories" on categories for all using(is_admin()) with check(is_admin());
create policy "admin manage products" on products for all using(is_admin()) with check(is_admin());
create policy "own profile read" on profiles for select using(id=auth.uid() or is_admin());
create policy "own profile update" on profiles for update using(id=auth.uid()) with check(id=auth.uid() and is_admin=(select is_admin from profiles where id=auth.uid()));
create policy "own addresses" on addresses for all using(user_id=auth.uid()) with check(user_id=auth.uid());
create policy "own wishlist" on wishlist for all using(user_id=auth.uid()) with check(user_id=auth.uid());
create policy "own cart" on cart_items for all using(user_id=auth.uid()) with check(user_id=auth.uid());
create policy "own orders read" on orders for select using(user_id=auth.uid() or is_admin());
create policy "admin update orders" on orders for update using(is_admin());
create policy "own order items read" on order_items for select using(exists(select 1 from orders o where o.id=order_id and (o.user_id=auth.uid() or is_admin())));
-- No insert policy on orders/order_items: customers can only create orders through place_order() below.

-- Server-side checkout: prices and stock are re-read from the database, never trusted from the browser.
create function place_order(p_items jsonb, p_address jsonb, p_slot text, p_payment text default 'cod') returns uuid
language plpgsql security definer set search_path=public as $$
declare it jsonb; pr products; q int; sub int:=0; del int; oid uuid; uid uuid:=auth.uid();
begin
 if uid is null then raise exception 'Please log in'; end if;
 if p_payment<>'cod' then raise exception 'Online payments are confirmed by the payment webhook'; end if;
 if jsonb_array_length(p_items)=0 then raise exception 'Basket is empty'; end if;
 for it in select * from jsonb_array_elements(p_items) loop
  q:=(it->>'qty')::int; if q<1 then raise exception 'Invalid quantity'; end if;
  select * into pr from products where id=(it->>'product_id')::uuid for update;
  if not found or not pr.is_available or pr.stock_qty<q then raise exception 'Not enough stock for %',coalesce(pr.name,'item'); end if;
  sub:=sub+pr.price_paise*q; end loop;
 del:=case when sub>=49900 then 0 else 4000 end;
 insert into orders(user_id,address,delivery_slot,payment_method,subtotal_paise,delivery_paise,total_paise)
  values(uid,p_address,p_slot,p_payment,sub,del,sub+del) returning id into oid;
 for it in select * from jsonb_array_elements(p_items) loop
  q:=(it->>'qty')::int; select * into pr from products where id=(it->>'product_id')::uuid;
  insert into order_items(order_id,product_id,name,unit_price_paise,qty) values(oid,pr.id,pr.name,pr.price_paise,q);
  update products set stock_qty=stock_qty-q where id=pr.id; end loop;
 delete from cart_items where user_id=uid;
 return oid;
end $$;
grant execute on function place_order to authenticated;

-- Seed data
insert into categories(name,slug,sort) values
('Fruits','fruits',0),
('Vegetables','vegetables',1),
('Dairy & Eggs','dairy-eggs',2),
('Bakery','bakery',3),
('Grains & Pulses','grains-pulses',4),
('Beverages','beverages',5),
('Snacks','snacks',6),
('Household Essentials','household-essentials',7);
insert into products(name,slug,description,category_id,price_paise,original_price_paise,unit,art,stock_qty,is_available,is_featured,popularity) values
('Alphonso Mangoes','alphonso-mangoes','Alphonso Mangoes – 1 kg. Quality-checked by Daily Basket.',(select id from categories where name='Fruits'),64900,79900,'1 kg','{"shape":"round","color":"#F3B23C","extra":["leaf"]}'::jsonb,30,true,true,95),
('Tomatoes','tomatoes','Tomatoes – 500 g. Quality-checked by Daily Basket.',(select id from categories where name='Vegetables'),3500,4000,'500 g','{"shape":"tomato","color":"#E34E3D","extra":["x","cool"]}'::jsonb,60,true,true,99),
('Bananas','bananas','Bananas – 6 pcs. Quality-checked by Daily Basket.',(select id from categories where name='Fruits'),4500,4500,'6 pcs','{"shape":"banana","color":"#F3D66C","extra":null}'::jsonb,45,true,true,80),
('Spinach','spinach','Spinach – 250 g. Quality-checked by Daily Basket.',(select id from categories where name='Vegetables'),2500,3000,'250 g','{"shape":"leaf","color":"#71966A","extra":null}'::jsonb,0,false,true,60),
('Potatoes','potatoes','Potatoes – 1 kg. Quality-checked by Daily Basket.',(select id from categories where name='Vegetables'),3800,4500,'1 kg','{"shape":"round","color":"#d9b98a","extra":null}'::jsonb,80,true,true,70),
('Onions','onions','Onions – 1 kg. Quality-checked by Daily Basket.',(select id from categories where name='Vegetables'),4200,4200,'1 kg','{"shape":"round","color":"#e9b8c4","extra":null}'::jsonb,50,true,true,72),
('Amul Milk','amul-milk','Amul Milk – 1 L. Quality-checked by Daily Basket.',(select id from categories where name='Dairy & Eggs'),7200,7200,'1 L','{"shape":"milk","color":"#8fc1e3","extra":null}'::jsonb,100,true,true,98),
('Brown Bread','brown-bread','Brown Bread – 400 g. Quality-checked by Daily Basket.',(select id from categories where name='Bakery'),5500,6000,'400 g','{"shape":"loaf","color":"#c58a4a","extra":null}'::jsonb,25,true,true,66),
('Eggs','eggs','Eggs – 12 pcs. Quality-checked by Daily Basket.',(select id from categories where name='Dairy & Eggs'),9600,10800,'12 pcs','{"shape":"round","color":"#fff","extra":null}'::jsonb,40,true,false,85),
('Basmati Rice','basmati-rice','Basmati Rice – 5 kg. Quality-checked by Daily Basket.',(select id from categories where name='Grains & Pulses'),64900,72000,'5 kg','{"shape":"sack","color":"#e7c47e","extra":null}'::jsonb,15,true,false,77),
('Toor Dal','toor-dal','Toor Dal – 1 kg. Quality-checked by Daily Basket.',(select id from categories where name='Grains & Pulses'),17900,19900,'1 kg','{"shape":"sack","color":"#F3D66C","extra":null}'::jsonb,22,true,false,60),
('Orange Juice','orange-juice','Orange Juice – 1 L. Quality-checked by Daily Basket.',(select id from categories where name='Beverages'),11500,13500,'1 L','{"shape":"bottle","color":"#F3A35C","extra":null}'::jsonb,18,true,false,68),
('Strawberries','strawberries','Strawberries – 250 g. Quality-checked by Daily Basket.',(select id from categories where name='Fruits'),14900,17900,'250 g','{"shape":"round","color":"#E34E3D","extra":["leaf"]}'::jsonb,20,true,false,90),
('Kashmiri Apples','kashmiri-apples','Kashmiri Apples – 1 kg. Quality-checked by Daily Basket.',(select id from categories where name='Fruits'),18900,21900,'1 kg','{"shape":"round","color":"#d9453a","extra":["leaf"]}'::jsonb,35,true,false,84),
('Green Grapes','green-grapes','Green Grapes – 500 g. Quality-checked by Daily Basket.',(select id from categories where name='Fruits'),8900,10900,'500 g','{"shape":"round","color":"#b9d56b","extra":["leaf"]}'::jsonb,28,true,false,71),
('Pomegranate','pomegranate','Pomegranate – 2 pcs. Quality-checked by Daily Basket.',(select id from categories where name='Fruits'),12900,12900,'2 pcs','{"shape":"round","color":"#b73a30","extra":["leaf"]}'::jsonb,0,false,false,64),
('Broccoli','broccoli','Broccoli – 1 pc. Quality-checked by Daily Basket.',(select id from categories where name='Vegetables'),6500,7500,'1 pc','{"shape":"broc","color":"#71966A","extra":["x","grump"]}'::jsonb,18,true,false,73),
('Carrots','carrots','Carrots – 500 g. Quality-checked by Daily Basket.',(select id from categories where name='Vegetables'),3000,3500,'500 g','{"shape":"leaf","color":"#F28C38","extra":null}'::jsonb,55,true,false,69),
('Avocados','avocados','Avocados – 2 pcs. Quality-checked by Daily Basket.',(select id from categories where name='Vegetables'),17900,19900,'2 pcs','{"shape":"avo","color":"#71966A","extra":["x","cool"]}'::jsonb,12,true,false,88),
('Green Capsicum','green-capsicum','Green Capsicum – 500 g. Quality-checked by Daily Basket.',(select id from categories where name='Vegetables'),4000,4500,'500 g','{"shape":"round","color":"#71966A","extra":null}'::jsonb,40,true,false,58),
('Amul Butter','amul-butter','Amul Butter – 100 g. Quality-checked by Daily Basket.',(select id from categories where name='Dairy & Eggs'),6200,6200,'100 g','{"shape":"milk","color":"#F3D66C","extra":null}'::jsonb,60,true,false,92),
('Fresh Paneer','fresh-paneer','Fresh Paneer – 200 g. Quality-checked by Daily Basket.',(select id from categories where name='Dairy & Eggs'),9000,10000,'200 g','{"shape":"loaf","color":"#fff0c8","extra":null}'::jsonb,25,true,false,81),
('Thick Curd','thick-curd','Thick Curd – 400 g. Quality-checked by Daily Basket.',(select id from categories where name='Dairy & Eggs'),4500,4800,'400 g','{"shape":"milk","color":"#8fc1e3","extra":null}'::jsonb,45,true,false,74),
('Cheese Slices','cheese-slices','Cheese Slices – 10 slices. Quality-checked by Daily Basket.',(select id from categories where name='Dairy & Eggs'),13000,15000,'10 slices','{"shape":"milk","color":"#F3A35C","extra":null}'::jsonb,16,true,false,62),
('Pav Buns','pav-buns','Pav Buns – 6 pcs. Quality-checked by Daily Basket.',(select id from categories where name='Bakery'),3000,3000,'6 pcs','{"shape":"loaf","color":"#e3b36a","extra":null}'::jsonb,30,true,false,83),
('Multigrain Bread','multigrain-bread','Multigrain Bread – 400 g. Quality-checked by Daily Basket.',(select id from categories where name='Bakery'),6500,7000,'400 g','{"shape":"loaf","color":"#a8743a","extra":null}'::jsonb,20,true,false,67),
('Butter Croissants','butter-croissants','Butter Croissants – 4 pcs. Quality-checked by Daily Basket.',(select id from categories where name='Bakery'),14000,16000,'4 pcs','{"shape":"loaf","color":"#e0a458","extra":["x","cool"]}'::jsonb,10,true,false,76),
('Wheat Rusk','wheat-rusk','Wheat Rusk – 300 g. Quality-checked by Daily Basket.',(select id from categories where name='Bakery'),5500,5500,'300 g','{"shape":"loaf","color":"#d9a35f","extra":null}'::jsonb,35,true,false,52),
('Whole Wheat Atta','whole-wheat-atta','Whole Wheat Atta – 5 kg. Quality-checked by Daily Basket.',(select id from categories where name='Grains & Pulses'),24900,27900,'5 kg','{"shape":"sack","color":"#d9b98a","extra":null}'::jsonb,26,true,false,86),
('Moong Dal','moong-dal','Moong Dal – 1 kg. Quality-checked by Daily Basket.',(select id from categories where name='Grains & Pulses'),15900,17500,'1 kg','{"shape":"sack","color":"#d6c35a","extra":null}'::jsonb,24,true,false,63),
('Chana Dal','chana-dal','Chana Dal – 1 kg. Quality-checked by Daily Basket.',(select id from categories where name='Grains & Pulses'),12900,13900,'1 kg','{"shape":"sack","color":"#e8b04a","extra":null}'::jsonb,30,true,false,59),
('Thick Poha','thick-poha','Thick Poha – 500 g. Quality-checked by Daily Basket.',(select id from categories where name='Grains & Pulses'),4800,5500,'500 g','{"shape":"sack","color":"#f3e3a0","extra":null}'::jsonb,33,true,false,57),
('Masala Peanuts','masala-peanuts','Masala Peanuts – 200 g. Quality-checked by Daily Basket.',(select id from categories where name='Snacks'),5500,6000,'200 g','{"shape":"sack","color":"#F3D66C","extra":["x","cool"]}'::jsonb,40,true,false,80),
('Banana Chips','banana-chips','Banana Chips – 150 g. Quality-checked by Daily Basket.',(select id from categories where name='Snacks'),6000,7000,'150 g','{"shape":"round","color":"#F3D66C","extra":null}'::jsonb,22,true,false,72),
('Digestive Biscuits','digestive-biscuits','Digestive Biscuits – 250 g. Quality-checked by Daily Basket.',(select id from categories where name='Snacks'),5500,6500,'250 g','{"shape":"loaf","color":"#c58a4a","extra":null}'::jsonb,38,true,false,78),
('Roasted Makhana','roasted-makhana','Roasted Makhana – 100 g. Quality-checked by Daily Basket.',(select id from categories where name='Snacks'),9900,11900,'100 g','{"shape":"round","color":"#fff0c8","extra":null}'::jsonb,14,true,false,66),
('Masala Chai','masala-chai','Masala Chai – 250 g. Quality-checked by Daily Basket.',(select id from categories where name='Beverages'),14500,16000,'250 g','{"shape":"sack","color":"#8a5a36","extra":null}'::jsonb,29,true,false,79),
('Filter Coffee','filter-coffee','Filter Coffee – 200 g. Quality-checked by Daily Basket.',(select id from categories where name='Beverages'),18500,20500,'200 g','{"shape":"sack","color":"#5a3a24","extra":null}'::jsonb,17,true,false,70),
('Coconut Water','coconut-water','Coconut Water – 200 ml. Quality-checked by Daily Basket.',(select id from categories where name='Beverages'),4000,4500,'200 ml','{"shape":"bottle","color":"#cfe0c9","extra":null}'::jsonb,48,true,false,61),
('Mango Lassi','mango-lassi','Mango Lassi – 250 ml. Quality-checked by Daily Basket.',(select id from categories where name='Beverages'),3500,3500,'250 ml','{"shape":"bottle","color":"#F3B23C","extra":null}'::jsonb,36,true,false,65),
('Dishwash Liquid','dishwash-liquid','Dishwash Liquid – 500 ml. Quality-checked by Daily Basket.',(select id from categories where name='Household Essentials'),12500,14500,'500 ml','{"shape":"bottle","color":"#71966A","extra":null}'::jsonb,32,true,false,68),
('Laundry Detergent','laundry-detergent','Laundry Detergent – 2 kg. Quality-checked by Daily Basket.',(select id from categories where name='Household Essentials'),32900,37900,'2 kg','{"shape":"sack","color":"#8fc1e3","extra":null}'::jsonb,19,true,false,64),
('Hand Wash Refill','hand-wash-refill','Hand Wash Refill – 750 ml. Quality-checked by Daily Basket.',(select id from categories where name='Household Essentials'),10500,10500,'750 ml','{"shape":"bottle","color":"#f4b6ad","extra":null}'::jsonb,27,true,false,56),
('Garbage Bags','garbage-bags','Garbage Bags – 30 pcs. Quality-checked by Daily Basket.',(select id from categories where name='Household Essentials'),9000,10000,'30 pcs','{"shape":"sack","color":"#171713","extra":["x","grump"]}'::jsonb,44,true,false,50);
