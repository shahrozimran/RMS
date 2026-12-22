import { readFile, readdir } from 'node:fs/promises'
import { PGlite } from '@electric-sql/pglite'
import { vector } from '@electric-sql/pglite-pgvector'

// Disposable PostgreSQL-compatible database only. Never reads .env or connects to Supabase.
export async function createOperationsDatabase() {
  const db = new PGlite({ extensions: { vector } })
  try {
    await db.exec(`create role anon; create role authenticated; create role service_role bypassrls;
      create schema auth; create table auth.users(id uuid primary key);
      create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
      create function auth.role() returns text language sql stable as $$ select nullif(current_setting('request.jwt.claim.role',true),'') $$;
      grant usage on schema public,auth to anon,authenticated,service_role;
      grant execute on all functions in schema auth to anon,authenticated,service_role;
      create publication supabase_realtime;
      create schema storage;
      create table storage.buckets(id text primary key,name text,public boolean,file_size_limit bigint,allowed_mime_types text[]);`)
    for (const file of (await readdir('supabase/migrations')).filter(file => file.endsWith('.sql')).sort()) {
      await db.exec((await readFile(`supabase/migrations/${file}`, 'utf8')).replace('CREATE EXTENSION IF NOT EXISTS "pgcrypto";', ''))
      if (file.startsWith('001_') || file.startsWith('010_')) {
        await db.exec('grant all on all tables in schema public to anon,authenticated,service_role; grant all on all sequences in schema public to anon,authenticated,service_role;')
      }
    }
    await db.exec("select set_config('request.jwt.claim.role','service_role',false)")
    return db
  } catch (error) { await db.close(); throw error }
}

export async function seedOperationsScenario(db) {
  const scalar = async (sql, values = []) => Object.values((await db.query(sql, values)).rows[0])[0]
  const auth = await scalar('insert into auth.users values(gen_random_uuid()) returning id')
  const admin = await scalar("insert into public.users(name,username,auth_user_id,role_id) values('Fixture Administrator','ops_admin',$1,1) returning id", [auth])
  const waiter = await scalar("insert into public.users(name,username,role_id,password_hash) values('Fixture Waiter','ops_waiter',3,'fixture-only-not-a-credential') returning id")
  const ingredient = await scalar("insert into public.ingredients(name,unit,quantity_available,reorder_threshold) values('Shared chicken','g',2000,200) returning id")
  const pizza = await scalar("insert into public.products(name,base_price,price_variants) values('Fixture pizza',10,'[{\"label\":\"Large\",\"price\":15}]') returning id")
  const burger = await scalar("insert into public.products(name,base_price) values('Fixture burger',8) returning id")
  await db.query('insert into public.product_ingredients(product_id,ingredient_id,quantity_used) values($1,$3,120),($2,$3,80)', [pizza, burger, ingredient])
  await db.query("insert into public.modifiers(product_id,name,price) values($1,'Extra chicken',2)", [pizza])
  await db.query("insert into public.shifts(staff_id) values($1)", [waiter])
  return { admin, waiter, ingredient, pizza, burger, auth }
}
