# Automatická upozornění na konec pauzy

## Stav produkce k 28. 12. 2026

V projektu `hrzdzhzcontrzfkgdjxt` byla ruční instalace `supabase_rest_install.sql`
dokončena. **Instalaci neopakuj.** Nepoužívej Alembic upgrade ani stamp.
Provozovatelka ověřila RLS, oprávnění všech tří RPC a úlohu
`gym-rest-timer-dispatch` s ID 1, intervalem 2 seconds, vlastníkem postgres
a stavem active=false. GYM_SCHEDULER_TOKEN je ve Vaultu i Edge Function Secrets.

Funkce gym-push-rest je nasazená s vypnutou kontrolou legacy JWT.
GET a POST bez podpisu i POST s chybným podpisem a náhodným UUID vrátily HTTP 403.
Na Renderu bylo GYM_REST_ENABLED=1 uloženo přes Save only. Nasazení Flasku a PWA
čeká na schválení. Zbývá ověřit platný podpis, roli Flasku, přepínání Cronu
a automatické doručení na zamčený iPhone.

Po nasazení otevři aplikaci online, vyčkej na aktivaci workeru v12-rest a znovu
otevři stránku pro zápis. Před přechodem offline ověř načtení historie a formuláře.
Při aktivaci worker odstraňuje staré CSRF hlavičky z IndexedDB. Při synchronizaci
je vynechá i v případě, že úklid úložiště selhal.

## Varianta B a produkční audit k 28. 12. 2026

Provozovatelka ověřila v projektu `hrzdzhzcontrzfkgdjxt` následující stav.

- PostgreSQL 17.6, pg_cron 1.6.4, pg_net 0.20.0 registrované v extensions,
  pgcrypto 1.3 a supabase_vault 0.3.1. HMAC a úklid historie dostupné.
  Před instalací poslední preflight potvrdil scheduler_secret_ready=true a job_exists=false.
  public.push_subscription měla aktivní RLS bez přímého přístupu čtyř API rolí.
- Data API zapnuté, Exposed schemas pouze public a graphql_public,
  Extra search path public a extensions. pg_graphql nebylo nainstalované.
  Jediná zjištěná funkce přístupná anon a authenticated byla graphql_public.graphql
  bez SECURITY DEFINER a bez nalezené reference na pg_net. Žádné pohledy ani
  materializované pohledy ve vystavených schématech. Audit běžných triggerů
  neoznačil žádný webhook. Aktivní systémový event trigger issue_pg_net_access.
- GET na neexistující relaci Data API s publishable klíčem a hlavičkou
  `Accept-Profile: net` vrátil HTTP 406, PGRST106, `Invalid schema: net`.
  Povolená schémata byla public a graphql_public. Test potvrzuje odmítnutí
  přímého výběru net přes PostgREST v době testu. Nepokrývá nepřímé RPC ani SQL.
- Vlastník supabase_admin udělil PUBLIC práva na frontu a odpovědi.
  PUBLIC má také přístup k sekvenci, USAGE na net a implicitní EXECUTE funkcí.
  Tyto granty ponecháváme. HMAC chrání identifikátor požadavku. Zápis do fronty
  by stále umožnil ztrátu nebo přesměrování požadavku. Do fronty proto patří
  pouze krátkodobý ticket a podpis, žádný opakovaně použitelný klíč ani odběr.

Soubory supabase_net_hardening.sql a supabase_net_rollback.sql jsou nepoužívaná
záložní varianta A. Nespouštěj je při instalaci ani návratu varianty B.
Po změně rozšíření, API, webhooků či veřejných RPC zopakuj kontrolu včetně
supabase_net_audit.sql. Při změně přístupových cest nejprve posuď dopad.

## Referenční postup pro novou instalaci

Na stávající produkci jsou kroky 1–5 a příprava Renderu hotové s výjimkou
přímého potvrzení role Flasku. Pokračuj až schváleným nasazením aplikace v kroku 6.

1. V Supabase ověř projekt podle adresy v supabase_rest_install.sql a spusť
   pouze supabase_rest_preflight.sql. Výstup neobsahuje hodnoty tajemství.
   Zkontroluj pgcrypto ve schématu extensions, oprávnění role postgres a přístup
   k historii Cronu. Očekávej hmac_ready, post_ready a can_clean_history true,
   job_exists a graphql_installed false. Před vytvořením tajemství je
   scheduler_secret_ready=false v pořádku. Pokud editor ukáže jen poslední
   výsledek, spusť jednotlivé SELECT dotazy zvlášť. Přes připojení aplikace ověř
   `SELECT current_user, current_schema();` (postgres, public). Výsledek ze
   SQL Editoru nedokládá roli Flasku.
2. Zkontroluj granty včetně děděných práv pro anon, authenticated a authenticator.
   Porovnej Dashboard, funkce a pohledy s auditem výše. SQL nevidí všechna
   nastavení brány. Při změnách nebo review_required=true zastav instalaci.
   Práva net jsou informativní. U Vaultu a Cronu musí zůstat omezení API rolí.
   Ponech Data API zapnuté kvůli RPC. Nevystavuj gym_rest, vault, net ani cron.
3. Po schválení založ samostatnou náhodnou hodnotu GYM_SCHEDULER_TOKEN
   (alespoň 32 náhodných bajtů v Base64URL) ve Vaultu a ve Function Secrets.
   Obě kopie musí být shodné. Hodnotu nedávej do textu SQL v repozitáři ani do
   příkazu Cronu. Stávající testovací token a VAPID klíče zůstávají stejné.
4. Zopakuj preflight, ověř scheduler_secret_ready=true a shodu obou kopií
   při uložení. SQL ověřuje pouze existenci a délku. Spusť celý
   supabase_rest_install.sql jednou jako postgres. Při chybě zastav postup.
   Znovu spusť preflight.
   Očekávej právě jeden job gym-rest-timer-dispatch se schedule '2 seconds'
   a active=false. Nové tabulky vyžadují RLS, RPC smí volat pouze důvěryhodný
   backend. Pro gym_rest_claim, gym_rest_current a gym_rest_finish očekávej
   EXECUTE pro service_role a postgres, žádné pro anon, authenticated a authenticator.
   Zapiš datum, projekt a skutečně provedený skript do evidence
   nasazení. Při pozdějším sjednocení Alembicu porovnej i ruční RPC a granty.
5. V Edge Functions vytvoř gym-push-rest z přesného obsahu
   supabase/functions/gym-push-rest/index.ts. U této funkce vypni legacy JWT kontrolu.
   Nasaď pouze tuto funkci. Ponech gym-push-test beze změny.
   Vlastní autentizací je HMAC-SHA256 nad UUID úlohy. Bez platného podpisu
   nesmí dojít k volání RPC. Ověř dostupnost systémových SUPABASE_URL
   a SUPABASE_SERVICE_ROLE_KEY pouze uvnitř Edge Function. Service role
   má široká oprávnění, nikdy nesmí být odeslána mimo pevný Supabase REST API.
6. Před aktivací ověř GET a POST bez podpisu a POST s neplatným podpisem
   na /functions/v1/gym-push-rest. Vždy očekávej 403. Po schválení nasazení
   nastav na Renderu GYM_REST_ENABLED=1 přes Save only a teprve poté odešli
   schválenou verzi do main (Auto-Deploy). Scheduler token na Render nepatří.
   Po úspěšném deployi ověř přihlášení a uložení série. Výchozí stav bez
   proměnné je vypnuto. V PWA jednou
   otevři aplikaci online, ověř novou verzi service workeru, zaregistruj zařízení
   přes Povolit oznámení a zvlášť zapni Upozornit na konec pauzy.
   Při výměně účtu na stejném telefonu nejdřív zvol Odhlásit odběr zařízení.
   Pouhé odhlášení z aplikace ruší časovač a zachovává vlastnictví odběru.

## Přijímací testy

Pro kontrolu aktivity stačí poslední SELECT z preflightu. Jediný dvousekundový
job běží při pending, queued nebo sending včetně krátkého dokončení odeslání.
Po posledním zpracování se deaktivuje. Volá přímo Supabase Edge Function.
Nepřidávej placený worker ani pravidelné probouzení Renderu. Při přiblížení
ke kvótám Free zastav nové plánování a nech doběhnout aktivní pauzy.

- Ověř HTTP 403 při chybějícím či neplatném podpisu a platný ruční test.
- Ulož sérii a zkontroluj active=true. Zamkni telefon. Po skončení mělo
  přijít jedno oznámení a poslední job se má přepnout na active=false.
- Ověř ruční start, rychlé změny ±15 s, restart a stop. Dvě zařízení
  různých účtů nesmějí ovlivnit své časovače. Současně zastav poslední
  a spusť jiný časovač. Job musí zůstat aktivní.
- Ověř opožděné požadavky, duplicitní ticket, síťový timeout, změnu odběru
  a odhlášení. Na testovacích odběrech ověř vyřazení při HTTP 404 a 410.
- Vyzkoušej návrat online před koncem i po konci pauzy. Replay staré série
  nesmí založit časovač. Ověř i uložení se simulovanou ztrátou odpovědi.
- Sleduj využití Free tarifů, počet spuštění a velikost databáze. Pro kontrolu
  používej pouze agregace stavů, nikdy nevypisuj Vault, obsah fronty ani odběry.

Čas zpracování je omezen 10 s po konci pauzy. Výsledek sent označuje přijetí
push službou. Nejasný výsledek se neopakuje. Mezi poslední kontrolou a odesláním
existuje krátké okno, ve kterém už změna nemusí zabránit doručení.
Bez připojení není zaručeno plánování ani zrušení. Po návratu online se
synchronizuje poslední požadovaný stav. Offline fronta tréninků funguje odděleně.

Úklid se provádí pouze při běhu tohoto jobu, maximálně jednou za šest hodin.
Maže jeho záznamy starší jednoho dne. V době nečinnosti poslední historie
zůstane do další aktivace. Identifikátory uložených sérií se uchovávají
pro deduplikaci i po smazání série. Jejich počet roste s počtem zápisů.

## Návrat zpět

Nejdřív zakaž nové plánování (GYM_REST_ENABLED=0 a restart aplikace).
Před odebráním RPC zastav příjem nových volání gym-push-rest a vyčkej
na doběhnutí rozpracovaných odeslání. Vypnutí Flasku samo nezruší existující
serverové pauzy. Spusť supabase_rest_rollback.sql pouze po ověření projektu
a po samostatném schválení. Zkontroluj, že job a RPC zmizely.
Rollback přesune nové tabulky do uzavřeného schématu gym_rest_archive.
Před opětovnou instalací ručně rozhodni o zachování evidence duplicit.
Rollback nemaže rozšíření, Vault, Edge Function, stávající odběry ani tréninky.
