-- =========================================
-- Migration: 20260624191332_34cf2403-7858-485f-b486-d679691b5642.sql
-- =========================================

-- =========================
-- ENUMS
-- =========================
CREATE TYPE public.app_role AS ENUM ('owner','manager','cashier','marketing','rider_manager','rider','customer');
CREATE TYPE public.order_status AS ENUM ('pending','confirmed','preparing','ready','picked_up','delivered','cancelled');
CREATE TYPE public.loyalty_tier AS ENUM ('bronze','silver','gold','platinum');
CREATE TYPE public.coupon_type AS ENUM ('percent','flat','free_delivery');
CREATE TYPE public.complaint_status AS ENUM ('open','in_progress','resolved','closed');

-- =========================
-- Generic updated_at trigger
-- =========================
CREATE OR REPLACE FUNCTION public.touch_updated_at()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
BEGIN NEW.updated_at = now(); RETURN NEW; END; $$;

-- =========================
-- PROFILES
-- =========================
CREATE TABLE public.profiles (
  id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  full_name TEXT,
  phone TEXT,
  address TEXT,
  lat DOUBLE PRECISION,
  lng DOUBLE PRECISION,
  coins INTEGER NOT NULL DEFAULT 0,
  lifetime_spend NUMERIC(12,2) NOT NULL DEFAULT 0,
  tier public.loyalty_tier NOT NULL DEFAULT 'bronze',
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
GRANT SELECT, INSERT, UPDATE ON public.profiles TO authenticated;
GRANT ALL ON public.profiles TO service_role;
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_profiles_updated BEFORE UPDATE ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.touch_updated_at();

-- =========================
-- USER ROLES
-- =========================
CREATE TABLE public.user_roles (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  role public.app_role NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (user_id, role)
);
GRANT SELECT ON public.user_roles TO authenticated;
GRANT ALL ON public.user_roles TO service_role;
ALTER TABLE public.user_roles ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.has_role(_user_id UUID, _role public.app_role)
RETURNS BOOLEAN LANGUAGE SQL STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role);
$$;

CREATE OR REPLACE FUNCTION public.is_staff(_user_id UUID)
RETURNS BOOLEAN LANGUAGE SQL STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles
    WHERE user_id = _user_id AND role IN ('owner','manager','cashier','marketing','rider_manager')
  );
$$;

-- Profiles policies
CREATE POLICY "Users read own profile" ON public.profiles FOR SELECT TO authenticated
  USING (auth.uid() = id OR public.is_staff(auth.uid()));
CREATE POLICY "Users update own profile" ON public.profiles FOR UPDATE TO authenticated
  USING (auth.uid() = id) WITH CHECK (auth.uid() = id);
CREATE POLICY "Staff update any profile" ON public.profiles FOR UPDATE TO authenticated
  USING (public.is_staff(auth.uid())) WITH CHECK (public.is_staff(auth.uid()));

-- user_roles policies
CREATE POLICY "Users read own roles" ON public.user_roles FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR public.has_role(auth.uid(), 'owner'));
CREATE POLICY "Owner manages roles" ON public.user_roles FOR ALL TO authenticated
  USING (public.has_role(auth.uid(),'owner')) WITH CHECK (public.has_role(auth.uid(),'owner'));

-- =========================
-- Auto-create profile + customer role on signup
-- =========================
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  INSERT INTO public.profiles (id, full_name, phone)
  VALUES (NEW.id, NEW.raw_user_meta_data->>'full_name', NEW.raw_user_meta_data->>'phone')
  ON CONFLICT (id) DO NOTHING;
  INSERT INTO public.user_roles (user_id, role) VALUES (NEW.id, 'customer')
  ON CONFLICT DO NOTHING;
  RETURN NEW;
END; $$;
CREATE TRIGGER on_auth_user_created AFTER INSERT ON auth.users
FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- =========================
-- CATEGORIES
-- =========================
CREATE TABLE public.categories (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL,
  image_url TEXT,
  sort_order INTEGER NOT NULL DEFAULT 0,
  active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
GRANT SELECT ON public.categories TO anon, authenticated;
GRANT ALL ON public.categories TO service_role;
ALTER TABLE public.categories ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_categories_updated BEFORE UPDATE ON public.categories FOR EACH ROW EXECUTE FUNCTION public.touch_updated_at();
CREATE POLICY "Anyone reads active categories" ON public.categories FOR SELECT
  USING (active OR public.is_staff(auth.uid()));
CREATE POLICY "Staff manage categories" ON public.categories FOR ALL TO authenticated
  USING (public.is_staff(auth.uid())) WITH CHECK (public.is_staff(auth.uid()));

-- =========================
-- MENU ITEMS
-- =========================
CREATE TABLE public.menu_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  category_id UUID REFERENCES public.categories(id) ON DELETE SET NULL,
  name TEXT NOT NULL,
  description TEXT,
  price NUMERIC(10,2) NOT NULL CHECK (price >= 0),
  image_url TEXT,
  available BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
GRANT SELECT ON public.menu_items TO anon, authenticated;
GRANT ALL ON public.menu_items TO service_role;
ALTER TABLE public.menu_items ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_menu_updated BEFORE UPDATE ON public.menu_items FOR EACH ROW EXECUTE FUNCTION public.touch_updated_at();
CREATE POLICY "Anyone reads available items" ON public.menu_items FOR SELECT
  USING (available OR public.is_staff(auth.uid()));
CREATE POLICY "Staff manage menu" ON public.menu_items FOR ALL TO authenticated
  USING (public.is_staff(auth.uid())) WITH CHECK (public.is_staff(auth.uid()));

-- =========================
-- RIDERS
-- =========================
CREATE TABLE public.riders (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id UUID NOT NULL UNIQUE REFERENCES public.profiles(id) ON DELETE CASCADE,
  vehicle TEXT,
  active BOOLEAN NOT NULL DEFAULT true,
  current_lat DOUBLE PRECISION,
  current_lng DOUBLE PRECISION,
  last_location_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
GRANT SELECT, UPDATE ON public.riders TO authenticated;
GRANT ALL ON public.riders TO service_role;
ALTER TABLE public.riders ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_riders_updated BEFORE UPDATE ON public.riders FOR EACH ROW EXECUTE FUNCTION public.touch_updated_at();
CREATE POLICY "Rider reads self, staff reads all, customers read assigned" ON public.riders FOR SELECT TO authenticated
  USING (profile_id = auth.uid() OR public.is_staff(auth.uid()) OR public.has_role(auth.uid(),'rider_manager'));
CREATE POLICY "Rider updates self" ON public.riders FOR UPDATE TO authenticated
  USING (profile_id = auth.uid()) WITH CHECK (profile_id = auth.uid());
CREATE POLICY "Staff manage riders" ON public.riders FOR ALL TO authenticated
  USING (public.is_staff(auth.uid())) WITH CHECK (public.is_staff(auth.uid()));

-- =========================
-- COUPONS
-- =========================
CREATE TABLE public.coupons (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  code TEXT NOT NULL UNIQUE,
  type public.coupon_type NOT NULL,
  value NUMERIC(10,2) NOT NULL DEFAULT 0,
  min_order NUMERIC(10,2) NOT NULL DEFAULT 0,
  expires_at TIMESTAMPTZ,
  active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
GRANT SELECT ON public.coupons TO authenticated;
GRANT ALL ON public.coupons TO service_role;
ALTER TABLE public.coupons ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_coupons_updated BEFORE UPDATE ON public.coupons FOR EACH ROW EXECUTE FUNCTION public.touch_updated_at();
CREATE POLICY "Authenticated reads active coupons" ON public.coupons FOR SELECT TO authenticated
  USING (active OR public.is_staff(auth.uid()));
CREATE POLICY "Staff manage coupons" ON public.coupons FOR ALL TO authenticated
  USING (public.is_staff(auth.uid())) WITH CHECK (public.is_staff(auth.uid()));

-- =========================
-- ORDERS
-- =========================
CREATE TABLE public.orders (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_number TEXT NOT NULL UNIQUE DEFAULT ('DC-' || to_char(now(),'YYMMDD') || '-' || lpad(floor(random()*100000)::text,5,'0')),
  customer_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  rider_id UUID REFERENCES public.riders(id) ON DELETE SET NULL,
  status public.order_status NOT NULL DEFAULT 'pending',
  subtotal NUMERIC(10,2) NOT NULL DEFAULT 0,
  delivery_fee NUMERIC(10,2) NOT NULL DEFAULT 0,
  discount NUMERIC(10,2) NOT NULL DEFAULT 0,
  coins_redeemed INTEGER NOT NULL DEFAULT 0,
  coins_earned INTEGER NOT NULL DEFAULT 0,
  total NUMERIC(10,2) NOT NULL DEFAULT 0,
  coupon_code TEXT,
  payment_method TEXT NOT NULL DEFAULT 'cod',
  address TEXT NOT NULL,
  phone TEXT NOT NULL,
  lat DOUBLE PRECISION,
  lng DOUBLE PRECISION,
  notes TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  delivered_at TIMESTAMPTZ
);
GRANT SELECT, INSERT, UPDATE ON public.orders TO authenticated;
GRANT ALL ON public.orders TO service_role;
ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_orders_updated BEFORE UPDATE ON public.orders FOR EACH ROW EXECUTE FUNCTION public.touch_updated_at();

CREATE POLICY "Customer reads own orders" ON public.orders FOR SELECT TO authenticated
  USING (customer_id = auth.uid()
    OR public.is_staff(auth.uid())
    OR EXISTS (SELECT 1 FROM public.riders r WHERE r.id = orders.rider_id AND r.profile_id = auth.uid()));
CREATE POLICY "Customer creates own order" ON public.orders FOR INSERT TO authenticated
  WITH CHECK (customer_id = auth.uid());
CREATE POLICY "Staff updates any order" ON public.orders FOR UPDATE TO authenticated
  USING (public.is_staff(auth.uid())
    OR EXISTS (SELECT 1 FROM public.riders r WHERE r.id = orders.rider_id AND r.profile_id = auth.uid()))
  WITH CHECK (true);

-- =========================
-- ORDER ITEMS
-- =========================
CREATE TABLE public.order_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  menu_item_id UUID REFERENCES public.menu_items(id) ON DELETE SET NULL,
  name TEXT NOT NULL,
  qty INTEGER NOT NULL CHECK (qty > 0),
  price NUMERIC(10,2) NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
GRANT SELECT, INSERT ON public.order_items TO authenticated;
GRANT ALL ON public.order_items TO service_role;
ALTER TABLE public.order_items ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Read items via order" ON public.order_items FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.orders o WHERE o.id = order_items.order_id
    AND (o.customer_id = auth.uid() OR public.is_staff(auth.uid())
      OR EXISTS (SELECT 1 FROM public.riders r WHERE r.id = o.rider_id AND r.profile_id = auth.uid()))));
CREATE POLICY "Insert items on own order" ON public.order_items FOR INSERT TO authenticated
  WITH CHECK (EXISTS (SELECT 1 FROM public.orders o WHERE o.id = order_items.order_id AND o.customer_id = auth.uid()));

-- =========================
-- COMPLAINTS
-- =========================
CREATE TABLE public.complaints (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id UUID REFERENCES public.orders(id) ON DELETE SET NULL,
  customer_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  subject TEXT NOT NULL,
  message TEXT NOT NULL,
  status public.complaint_status NOT NULL DEFAULT 'open',
  resolution TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
GRANT SELECT, INSERT, UPDATE ON public.complaints TO authenticated;
GRANT ALL ON public.complaints TO service_role;
ALTER TABLE public.complaints ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_complaints_updated BEFORE UPDATE ON public.complaints FOR EACH ROW EXECUTE FUNCTION public.touch_updated_at();
CREATE POLICY "Customer reads own complaints" ON public.complaints FOR SELECT TO authenticated
  USING (customer_id = auth.uid() OR public.is_staff(auth.uid()));
CREATE POLICY "Customer files complaint" ON public.complaints FOR INSERT TO authenticated
  WITH CHECK (customer_id = auth.uid());
CREATE POLICY "Staff manages complaints" ON public.complaints FOR UPDATE TO authenticated
  USING (public.is_staff(auth.uid())) WITH CHECK (public.is_staff(auth.uid()));

-- =========================
-- LOYALTY RULES (singleton)
-- =========================
CREATE TABLE public.loyalty_rules (
  id INTEGER PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  coins_per_100 INTEGER NOT NULL DEFAULT 5,
  redeem_rate NUMERIC(6,2) NOT NULL DEFAULT 1.00, -- 1 coin = 1 BDT discount
  silver_threshold NUMERIC(10,2) NOT NULL DEFAULT 5000,
  gold_threshold NUMERIC(10,2) NOT NULL DEFAULT 20000,
  platinum_threshold NUMERIC(10,2) NOT NULL DEFAULT 50000,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
GRANT SELECT ON public.loyalty_rules TO authenticated;
GRANT ALL ON public.loyalty_rules TO service_role;
ALTER TABLE public.loyalty_rules ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_loyalty_updated BEFORE UPDATE ON public.loyalty_rules FOR EACH ROW EXECUTE FUNCTION public.touch_updated_at();
CREATE POLICY "Authenticated reads loyalty rules" ON public.loyalty_rules FOR SELECT TO authenticated USING (true);
CREATE POLICY "Owner updates loyalty rules" ON public.loyalty_rules FOR UPDATE TO authenticated
  USING (public.has_role(auth.uid(),'owner')) WITH CHECK (public.has_role(auth.uid(),'owner'));
INSERT INTO public.loyalty_rules (id) VALUES (1);

-- =========================
-- NOTIFICATIONS
-- =========================
CREATE TABLE public.notifications (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  title TEXT NOT NULL,
  body TEXT,
  read BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
GRANT SELECT, UPDATE ON public.notifications TO authenticated;
GRANT ALL ON public.notifications TO service_role;
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;
CREATE POLICY "User reads own notifications" ON public.notifications FOR SELECT TO authenticated
  USING (user_id = auth.uid());
CREATE POLICY "User marks own notification read" ON public.notifications FOR UPDATE TO authenticated
  USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());

-- =========================
-- Loyalty award trigger on delivery
-- =========================
CREATE OR REPLACE FUNCTION public.award_loyalty_on_delivery()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE rules public.loyalty_rules; earn INTEGER; new_spend NUMERIC; new_tier public.loyalty_tier;
BEGIN
  IF NEW.status = 'delivered' AND (OLD.status IS DISTINCT FROM 'delivered') THEN
    SELECT * INTO rules FROM public.loyalty_rules WHERE id = 1;
    earn := floor(NEW.total / 100) * rules.coins_per_100;
    NEW.coins_earned := earn;
    NEW.delivered_at := now();

    UPDATE public.profiles
       SET coins = coins + earn,
           lifetime_spend = lifetime_spend + NEW.total
     WHERE id = NEW.customer_id
    RETURNING lifetime_spend INTO new_spend;

    IF new_spend >= rules.platinum_threshold THEN new_tier := 'platinum';
    ELSIF new_spend >= rules.gold_threshold THEN new_tier := 'gold';
    ELSIF new_spend >= rules.silver_threshold THEN new_tier := 'silver';
    ELSE new_tier := 'bronze'; END IF;

    UPDATE public.profiles SET tier = new_tier WHERE id = NEW.customer_id;

    INSERT INTO public.notifications (user_id, title, body)
    VALUES (NEW.customer_id, 'Order delivered',
      'You earned ' || earn || ' coins from order ' || NEW.order_number || '.');
  END IF;
  RETURN NEW;
END; $$;
CREATE TRIGGER trg_orders_award_loyalty BEFORE UPDATE ON public.orders
FOR EACH ROW EXECUTE FUNCTION public.award_loyalty_on_delivery();

-- =========================
-- Realtime publication
-- =========================
ALTER PUBLICATION supabase_realtime ADD TABLE public.orders;
ALTER PUBLICATION supabase_realtime ADD TABLE public.riders;
ALTER PUBLICATION supabase_realtime ADD TABLE public.notifications;

-- =========================
-- Seed: categories + menu items
-- =========================
INSERT INTO public.categories (name, sort_order) VALUES
  ('Chap', 1), ('Rice & Biryani', 2), ('Kebab', 3), ('Drinks', 4), ('Desserts', 5);

INSERT INTO public.menu_items (category_id, name, description, price)
SELECT c.id, m.name, m.description, m.price FROM (VALUES
  ('Chap', 'Chicken Chap', 'Signature Dighir Chap with rich gravy', 180),
  ('Chap', 'Beef Chap', 'Slow-cooked beef chap', 250),
  ('Chap', 'Mutton Chap', 'Tender mutton chap', 320),
  ('Rice & Biryani', 'Chicken Biryani', 'Aromatic basmati biryani', 220),
  ('Rice & Biryani', 'Beef Tehari', 'Bangladeshi tehari', 240),
  ('Kebab', 'Chicken Reshmi Kebab', 'Creamy grilled kebab', 200),
  ('Kebab', 'Seekh Kebab', 'Spiced minced meat skewers', 180),
  ('Drinks', 'Borhani', 'Traditional yogurt drink', 60),
  ('Drinks', 'Coca Cola 250ml', 'Chilled cola', 30),
  ('Desserts', 'Firni', 'Rice pudding', 80)
) AS m(category, name, description, price)
JOIN public.categories c ON c.name = m.category;

INSERT INTO public.coupons (code, type, value, min_order)
VALUES ('WELCOME50', 'flat', 50, 300), ('FREESHIP', 'free_delivery', 0, 200);



-- =========================================
-- Migration: 20260624205621_7ef0fa0a-a62d-43da-ac61-4e7c7776bd09.sql
-- =========================================
CREATE TABLE public.promo_banners (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  title text,
  subtitle text,
  image_url text NOT NULL,
  link_url text,
  sort_order integer NOT NULL DEFAULT 0,
  active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT ON public.promo_banners TO anon, authenticated;
GRANT INSERT, UPDATE, DELETE ON public.promo_banners TO authenticated;
GRANT ALL ON public.promo_banners TO service_role;
ALTER TABLE public.promo_banners ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Anyone can view active banners" ON public.promo_banners FOR SELECT USING (true);
CREATE POLICY "Staff can manage banners" ON public.promo_banners FOR ALL TO authenticated USING (public.is_staff(auth.uid())) WITH CHECK (public.is_staff(auth.uid()));
CREATE TRIGGER promo_banners_touch BEFORE UPDATE ON public.promo_banners FOR EACH ROW EXECUTE FUNCTION public.touch_updated_at();


-- =========================================
-- Migration: 20260624210949_3ef19b4f-4722-4f67-ad58-02f9b11ec5c2.sql
-- =========================================
CREATE POLICY "Public can read menu images" ON storage.objects FOR SELECT USING (bucket_id = 'menu-images');
CREATE POLICY "Staff can upload menu images" ON storage.objects FOR INSERT TO authenticated WITH CHECK (bucket_id = 'menu-images' AND public.is_staff(auth.uid()));
CREATE POLICY "Staff can update menu images" ON storage.objects FOR UPDATE TO authenticated USING (bucket_id = 'menu-images' AND public.is_staff(auth.uid()));
CREATE POLICY "Staff can delete menu images" ON storage.objects FOR DELETE TO authenticated USING (bucket_id = 'menu-images' AND public.is_staff(auth.uid()));


-- =========================================
-- Migration: 20260624211749_4060cf2b-4da1-4ae5-bf6c-53bcb904d019.sql
-- =========================================
ALTER TABLE public.menu_items ADD COLUMN IF NOT EXISTS is_top_pick BOOLEAN NOT NULL DEFAULT false;
CREATE INDEX IF NOT EXISTS menu_items_is_top_pick_idx ON public.menu_items (is_top_pick) WHERE is_top_pick = true;


-- =========================================
-- Migration: 20260624215726_3aa56f60-cc1f-428c-9c89-25657f53e1f7.sql
-- =========================================
CREATE TABLE public.popup_banners (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  title TEXT,
  image_url TEXT NOT NULL,
  link_url TEXT,
  active BOOLEAN NOT NULL DEFAULT true,
  sort_order INTEGER NOT NULL DEFAULT 0,
  start_at TIMESTAMPTZ,
  end_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

GRANT SELECT ON public.popup_banners TO anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.popup_banners TO authenticated;
GRANT ALL ON public.popup_banners TO service_role;

ALTER TABLE public.popup_banners ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Anyone can view active popup banners"
ON public.popup_banners FOR SELECT
USING (active = true);

CREATE POLICY "Staff can manage popup banners"
ON public.popup_banners FOR ALL
TO authenticated
USING (
  public.has_role(auth.uid(), 'owner')
  OR public.has_role(auth.uid(), 'manager')
  OR public.has_role(auth.uid(), 'marketing')
)
WITH CHECK (
  public.has_role(auth.uid(), 'owner')
  OR public.has_role(auth.uid(), 'manager')
  OR public.has_role(auth.uid(), 'marketing')
);

CREATE TRIGGER popup_banners_updated_at
BEFORE UPDATE ON public.popup_banners
FOR EACH ROW EXECUTE FUNCTION public.touch_updated_at();


-- =========================================
-- Migration: 20260624221638_bf412d3a-7ac1-4d93-94fb-ba0e029a56a8.sql
-- =========================================
CREATE TABLE public.app_settings (
  id INTEGER PRIMARY KEY DEFAULT 1,
  support_phone TEXT,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT app_settings_singleton CHECK (id = 1)
);
INSERT INTO public.app_settings (id, support_phone) VALUES (1, '') ON CONFLICT DO NOTHING;
GRANT SELECT ON public.app_settings TO anon, authenticated;
GRANT ALL ON public.app_settings TO service_role;
GRANT UPDATE, INSERT ON public.app_settings TO authenticated;
ALTER TABLE public.app_settings ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Anyone can read app settings" ON public.app_settings FOR SELECT USING (true);
CREATE POLICY "Staff can update app settings" ON public.app_settings FOR UPDATE TO authenticated USING (public.is_staff(auth.uid())) WITH CHECK (public.is_staff(auth.uid()));
CREATE POLICY "Staff can insert app settings" ON public.app_settings FOR INSERT TO authenticated WITH CHECK (public.is_staff(auth.uid()));


-- =========================================
-- Migration: 20260625184340_b5b183f7-3493-41ad-b644-c07005e71f2a.sql
-- =========================================

CREATE TABLE public.loyalty_tiers (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  name TEXT NOT NULL UNIQUE,
  min_spend NUMERIC NOT NULL DEFAULT 0,
  discount_pct NUMERIC NOT NULL DEFAULT 0,
  color TEXT NOT NULL DEFAULT '#a78bfa',
  icon TEXT NOT NULL DEFAULT 'sparkles',
  perks TEXT[] NOT NULL DEFAULT '{}',
  sort_order INTEGER NOT NULL DEFAULT 0,
  active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

GRANT SELECT ON public.loyalty_tiers TO anon, authenticated;
GRANT INSERT, UPDATE, DELETE ON public.loyalty_tiers TO authenticated;
GRANT ALL ON public.loyalty_tiers TO service_role;

ALTER TABLE public.loyalty_tiers ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Anyone can view active tiers"
  ON public.loyalty_tiers FOR SELECT
  USING (active = true OR public.has_role(auth.uid(), 'owner'));

CREATE POLICY "Owner can manage tiers"
  ON public.loyalty_tiers FOR ALL
  TO authenticated
  USING (public.has_role(auth.uid(), 'owner'))
  WITH CHECK (public.has_role(auth.uid(), 'owner'));

CREATE TRIGGER loyalty_tiers_updated_at
  BEFORE UPDATE ON public.loyalty_tiers
  FOR EACH ROW EXECUTE FUNCTION public.touch_updated_at();

INSERT INTO public.loyalty_tiers (name, min_spend, discount_pct, color, icon, perks, sort_order) VALUES
  ('Bronze',   0,     0,  '#b45309', 'medal',    ARRAY['Welcome tier','Earn coins on every order'], 1),
  ('Silver',   5000,  3,  '#64748b', 'award',    ARRAY['3% off all orders','Priority support'],     2),
  ('Gold',     20000, 7,  '#ca8a04', 'trophy',   ARRAY['7% off all orders','Free delivery on ৳500+'], 3),
  ('Platinum', 50000, 12, '#7c3aed', 'crown',    ARRAY['12% off all orders','Free delivery','Exclusive items'], 4);



-- =========================================
-- Migration: 20260625190721_3146162c-4c82-42f2-8d1a-d291b425a788.sql
-- =========================================

-- Make notifications support broadcasts
ALTER TABLE public.notifications ALTER COLUMN user_id DROP NOT NULL;
ALTER TABLE public.notifications ADD COLUMN IF NOT EXISTS is_broadcast boolean NOT NULL DEFAULT false;

-- Refresh policies
DROP POLICY IF EXISTS "Users see their notifications" ON public.notifications;
DROP POLICY IF EXISTS "Users can read own notifications" ON public.notifications;
DROP POLICY IF EXISTS "notifications_select_own_or_broadcast" ON public.notifications;
DROP POLICY IF EXISTS "notifications_insert_staff" ON public.notifications;
DROP POLICY IF EXISTS "notifications_update_own" ON public.notifications;

CREATE POLICY "notifications_select_own_or_broadcast"
ON public.notifications FOR SELECT
TO authenticated
USING (is_broadcast = true OR user_id = auth.uid());

CREATE POLICY "notifications_insert_staff"
ON public.notifications FOR INSERT
TO authenticated
WITH CHECK (public.is_staff(auth.uid()));

CREATE POLICY "notifications_update_own"
ON public.notifications FOR UPDATE
TO authenticated
USING (user_id = auth.uid())
WITH CHECK (user_id = auth.uid());

-- Enable Realtime
ALTER TABLE public.notifications REPLICA IDENTITY FULL;
ALTER TABLE public.orders REPLICA IDENTITY FULL;

DO $$
BEGIN
  BEGIN
    EXECUTE 'ALTER PUBLICATION supabase_realtime ADD TABLE public.notifications';
  EXCEPTION WHEN duplicate_object THEN NULL; END;
  BEGIN
    EXECUTE 'ALTER PUBLICATION supabase_realtime ADD TABLE public.orders';
  EXCEPTION WHEN duplicate_object THEN NULL; END;
END $$;



-- =========================================
-- Migration: 20260625212957_1da8f3a1-1e35-4abd-997a-314ce89d2e6f.sql
-- =========================================

ALTER TABLE public.orders ALTER COLUMN customer_id DROP NOT NULL;
ALTER TABLE public.orders ADD COLUMN IF NOT EXISTS guest_name text;



-- =========================================
-- Migration: 20260626151152_8182561b-ceed-4ce1-ab0e-94a36b72db16.sql
-- =========================================

CREATE TABLE IF NOT EXISTS public.daily_order_counters (
  day DATE PRIMARY KEY,
  last_no INTEGER NOT NULL DEFAULT 0
);
GRANT SELECT ON public.daily_order_counters TO authenticated;
GRANT ALL ON public.daily_order_counters TO service_role;
ALTER TABLE public.daily_order_counters ENABLE ROW LEVEL SECURITY;
CREATE POLICY "staff read counters" ON public.daily_order_counters
  FOR SELECT TO authenticated USING (public.is_staff(auth.uid()));

CREATE OR REPLACE FUNCTION public.assign_order_number()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  today DATE := (now() AT TIME ZONE 'Asia/Dhaka')::date;
  next_no INTEGER;
BEGIN
  INSERT INTO public.daily_order_counters(day, last_no)
  VALUES (today, 1)
  ON CONFLICT (day) DO UPDATE SET last_no = public.daily_order_counters.last_no + 1
  RETURNING last_no INTO next_no;

  NEW.order_number := 'DC-' || to_char(today, 'YYYY') || '-' || lpad(next_no::text, 4, '0');
  RETURN NEW;
END;
$$;

ALTER TABLE public.orders ALTER COLUMN order_number DROP NOT NULL;
ALTER TABLE public.orders ALTER COLUMN order_number DROP DEFAULT;

DROP TRIGGER IF EXISTS trg_assign_order_number ON public.orders;
CREATE TRIGGER trg_assign_order_number
  BEFORE INSERT ON public.orders
  FOR EACH ROW
  EXECUTE FUNCTION public.assign_order_number();



-- =========================================
-- Migration: 20260708144717_204d5e91-d0ea-4b1f-afeb-ec6525328ee0.sql
-- =========================================
UPDATE auth.users SET encrypted_password = crypt('Admin@123', gen_salt('bf')), email_confirmed_at = COALESCE(email_confirmed_at, now()), updated_at = now() WHERE email IN ('owner@test.com','admin@test.com');


-- =========================================
-- Migration: 20260708145919_d1ca6f32-adbb-48f0-b92c-d45057e48fd8.sql
-- =========================================
CREATE OR REPLACE FUNCTION public.assign_order_number()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  today DATE := (now() AT TIME ZONE 'Asia/Dhaka')::date;
  next_no INTEGER;
BEGIN
  INSERT INTO public.daily_order_counters(day, last_no)
  VALUES (today, 1)
  ON CONFLICT (day) DO UPDATE SET last_no = public.daily_order_counters.last_no + 1
  RETURNING last_no INTO next_no;

  NEW.order_number := 'DC-' || to_char(today, 'YYMMDD') || '-' || lpad(next_no::text, 4, '0');
  RETURN NEW;
END;
$$;


-- =========================================
-- Migration: 20260716000027_7c6b7f88-fd0b-4741-b90e-75253c2fea2c.sql
-- =========================================

-- Performance indexes
CREATE INDEX IF NOT EXISTS idx_orders_created_at ON public.orders (created_at DESC);
CREATE INDEX IF NOT EXISTS idx_notifications_user_created ON public.notifications (user_id, created_at DESC);

-- Nightly cleanup of old read notifications
CREATE EXTENSION IF NOT EXISTS pg_cron;

CREATE OR REPLACE FUNCTION public.cleanup_old_notifications()
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  DELETE FROM public.notifications
  WHERE read = true
    AND created_at < now() - INTERVAL '30 days';
$$;

-- Unschedule if it already exists (idempotent), then schedule at 03:00 UTC daily
DO $$
BEGIN
  PERFORM cron.unschedule('cleanup-old-notifications');
EXCEPTION WHEN OTHERS THEN NULL;
END $$;

SELECT cron.schedule(
  'cleanup-old-notifications',
  '0 3 * * *',
  $$ SELECT public.cleanup_old_notifications(); $$
);



-- =========================================
-- Migration: 20260716000119_687398fa-fa24-40c8-899d-59f8fe7d9f71.sql
-- =========================================

REVOKE ALL ON FUNCTION public.cleanup_old_notifications() FROM PUBLIC, anon, authenticated;



-- =========================================
-- Migration: 20260717131823_a3295a9c-c8b4-41f4-8438-1eee1491a409.sql
-- =========================================
-- Push subscriptions
CREATE TABLE public.push_subscriptions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID REFERENCES auth.users(id) ON DELETE CASCADE,
  endpoint TEXT NOT NULL UNIQUE,
  p256dh TEXT NOT NULL,
  auth TEXT NOT NULL,
  user_agent TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  last_used_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

GRANT SELECT, INSERT, UPDATE, DELETE ON public.push_subscriptions TO authenticated;
GRANT ALL ON public.push_subscriptions TO service_role;

ALTER TABLE public.push_subscriptions ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Users manage own subscriptions"
  ON public.push_subscriptions
  FOR ALL TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

CREATE INDEX idx_push_subs_user ON public.push_subscriptions(user_id);

-- Add notification type column for icon/color theming
ALTER TABLE public.notifications ADD COLUMN IF NOT EXISTS type TEXT DEFAULT 'system';
ALTER TABLE public.notifications ADD COLUMN IF NOT EXISTS url TEXT;



-- =========================================
-- Migration: 20260718084518_fa6f1857-4e87-4709-9b56-edad34924b17.sql
-- =========================================
-- Allow owners/staff to read push subscriptions and delete stale ones so
-- the sendPush server function can operate through the RLS-scoped client
-- (SUPABASE_SERVICE_ROLE_KEY is not exposed to the TanStack runtime).

CREATE POLICY "Staff can view all push subscriptions"
ON public.push_subscriptions FOR SELECT TO authenticated
USING (public.has_role(auth.uid(), 'owner') OR public.is_staff(auth.uid()));

CREATE POLICY "Staff can delete stale push subscriptions"
ON public.push_subscriptions FOR DELETE TO authenticated
USING (public.has_role(auth.uid(), 'owner') OR public.is_staff(auth.uid()));

CREATE POLICY "Staff can view all user roles"
ON public.user_roles FOR SELECT TO authenticated
USING (public.has_role(auth.uid(), 'owner') OR public.is_staff(auth.uid()));


-- =========================================
-- Migration: 20260718084954_05959416-6cb8-41a1-8412-635ce2bce922.sql
-- =========================================
GRANT SELECT ON public.coupons TO anon;
CREATE POLICY "Anon reads active coupons" ON public.coupons FOR SELECT TO anon
USING (active = true);


-- =========================================
-- Migration: 20260805185958_1a29886d-fe8e-4e03-bd30-c4dc8841d1d1.sql
-- =========================================

-- 1. app_settings: restrict public read
DROP POLICY IF EXISTS "Anyone can read app settings" ON public.app_settings;
CREATE POLICY "Authenticated can read app settings"
  ON public.app_settings FOR SELECT TO authenticated USING (true);
REVOKE SELECT ON public.app_settings FROM anon;

-- 2. notifications: broadcast rows must be untargeted announcements
DROP POLICY IF EXISTS "notifications_select_own_or_broadcast" ON public.notifications;
DROP POLICY IF EXISTS "User reads own notifications" ON public.notifications;
CREATE POLICY "notifications_select_own_or_broadcast"
  ON public.notifications FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR (is_broadcast = true AND user_id IS NULL));

-- 3. orders: split staff vs rider update
DROP POLICY IF EXISTS "Staff updates any order" ON public.orders;
CREATE POLICY "Staff updates any order"
  ON public.orders FOR UPDATE TO authenticated
  USING (is_staff(auth.uid())) WITH CHECK (is_staff(auth.uid()));
CREATE POLICY "Rider updates assigned order"
  ON public.orders FOR UPDATE TO authenticated
  USING (EXISTS (SELECT 1 FROM public.riders r WHERE r.id = orders.rider_id AND r.profile_id = auth.uid()))
  WITH CHECK (EXISTS (SELECT 1 FROM public.riders r WHERE r.id = orders.rider_id AND r.profile_id = auth.uid()));

CREATE OR REPLACE FUNCTION public.enforce_rider_order_update()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
BEGIN
  IF auth.uid() IS NULL OR public.is_staff(auth.uid()) THEN
    RETURN NEW;
  END IF;
  IF EXISTS (SELECT 1 FROM public.riders r WHERE r.id = OLD.rider_id AND r.profile_id = auth.uid()) THEN
    IF NEW.customer_id IS DISTINCT FROM OLD.customer_id
       OR NEW.rider_id IS DISTINCT FROM OLD.rider_id
       OR NEW.subtotal IS DISTINCT FROM OLD.subtotal
       OR NEW.delivery_fee IS DISTINCT FROM OLD.delivery_fee
       OR NEW.discount IS DISTINCT FROM OLD.discount
       OR NEW.coins_redeemed IS DISTINCT FROM OLD.coins_redeemed
       OR NEW.coins_earned IS DISTINCT FROM OLD.coins_earned
       OR NEW.total IS DISTINCT FROM OLD.total
       OR NEW.coupon_code IS DISTINCT FROM OLD.coupon_code
       OR NEW.payment_method IS DISTINCT FROM OLD.payment_method
       OR NEW.order_number IS DISTINCT FROM OLD.order_number
       OR NEW.address IS DISTINCT FROM OLD.address
       OR NEW.phone IS DISTINCT FROM OLD.phone
       OR NEW.guest_name IS DISTINCT FROM OLD.guest_name THEN
      RAISE EXCEPTION 'Riders may only update delivery status and location';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.enforce_rider_order_update() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_orders_rider_guard ON public.orders;
CREATE TRIGGER trg_orders_rider_guard
  BEFORE UPDATE ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.enforce_rider_order_update();

-- 4. promo_banners: only active rows public
DROP POLICY IF EXISTS "Anyone can view active banners" ON public.promo_banners;
CREATE POLICY "Anyone can view active banners"
  ON public.promo_banners FOR SELECT USING (active = true OR is_staff(auth.uid()));

-- 5. Revoke EXECUTE on internal SECURITY DEFINER / trigger functions
REVOKE ALL ON FUNCTION public.assign_order_number() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.award_loyalty_on_delivery() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cleanup_old_notifications() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.touch_updated_at() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.has_role(uuid, public.app_role) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_staff(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_role(uuid, public.app_role) TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_staff(uuid) TO authenticated;



-- =========================================
-- Migration: 20260805190211_5b61ad27-81ef-4960-9981-f95d4cc82448.sql
-- =========================================
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'rls_auto_enable') THEN
    REVOKE ALL ON FUNCTION public.rls_auto_enable() FROM PUBLIC, anon, authenticated;
  END IF;
END $$;


-- =========================================
-- Migration: 20260805190846_0e996885-0413-4ab1-ab56-b469f0dc2042.sql
-- =========================================

-- categories
DROP POLICY IF EXISTS "Anyone reads active categories" ON public.categories;
CREATE POLICY "Anon reads active categories" ON public.categories FOR SELECT TO anon USING (active);
CREATE POLICY "Auth reads categories" ON public.categories FOR SELECT TO authenticated USING (active OR is_staff(auth.uid()));

-- menu_items
DROP POLICY IF EXISTS "Anyone reads available items" ON public.menu_items;
CREATE POLICY "Anon reads available items" ON public.menu_items FOR SELECT TO anon USING (available);
CREATE POLICY "Auth reads menu items" ON public.menu_items FOR SELECT TO authenticated USING (available OR is_staff(auth.uid()));

-- promo_banners
DROP POLICY IF EXISTS "Anyone can view active banners" ON public.promo_banners;
CREATE POLICY "Anon views active banners" ON public.promo_banners FOR SELECT TO anon USING (active = true);
CREATE POLICY "Auth views banners" ON public.promo_banners FOR SELECT TO authenticated USING (active = true OR is_staff(auth.uid()));

-- loyalty_tiers
DROP POLICY IF EXISTS "Anyone can view active tiers" ON public.loyalty_tiers;
CREATE POLICY "Anon views active tiers" ON public.loyalty_tiers FOR SELECT TO anon USING (active = true);
CREATE POLICY "Auth views tiers" ON public.loyalty_tiers FOR SELECT TO authenticated USING (active = true OR has_role(auth.uid(), 'owner'::app_role));

-- popup_banners: restrict the public policy to anon + add authenticated equivalent
DROP POLICY IF EXISTS "Anyone can view active popup banners" ON public.popup_banners;
CREATE POLICY "Anon views active popups" ON public.popup_banners FOR SELECT TO anon USING (active = true);
CREATE POLICY "Auth views popups" ON public.popup_banners FOR SELECT TO authenticated USING (active = true OR is_staff(auth.uid()));



