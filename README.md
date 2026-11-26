# Kellyxír · beta pro prezentaci

## Spuštění prezentace

Rozbal celý ZIP do jedné složky a otevři **`prezentace.html`** v prohlížeči. Ukázka funguje bez nastavení databáze a bez internetu. Na přihlašovací obrazovce si můžeš vybrat manažera, HPP nebo brigádníka. Mezi rolemi přepneš odhlášením a výběrem dalšího účtu v tomtéž prohlížeči.

Ukázková data používají fiktivní jména. Přehled má schválenou tržbu a rozpis s nadcházející akcí. Manažer může schválit žádost o směnu a předanou uzávěrku se dvěma výplatami. HPP může otevřít uzávěrku svého dne, potvrdit každou výplatu zvlášť a předat ji manažerovi. Brigádník může upravit dostupnost, požádat o směnu a sledovat stav vlastní žádosti. Změny v ukázce se v tomtéž prohlížeči zachovají i po obnovení stránky.

Samotné **`index.html`** s prázdným `config.js` otevře demo bez předvyplněného rozpisu a uzávěrek. Prezentace má vlastní ukázková data.

## Co nahrát na GitHub

Nahraj **rozbalený obsah** ZIPu do složky, ze které GitHub Pages publikuje. `index.html` je hlavní stránka. Na konci adresy webu přidej `/prezentace.html` pro otevření ukázky.

| Soubor nebo složka | Obsah |
|---|---|
| `prezentace.html` | Vstup do ukázky s fiktivními daty |
| `index.html` | Aplikace s vloženým JavaScriptem, styly a fonty Pirata One a Inter |
| `Inter-OFL.txt`, `PirataOne-OFL.txt` | Licence fontů |
| `config.js`, `supabase.js` | Nastavení připojení a klient Supabase |
| `supabase/` | Databázové migrace a funkce pro pozvánky |

Pro opravu dříve nahrané bety v demo režimu stačí v existujícím repozitáři nahradit index.html. Ukázku s fiktivními daty otevřeš i přidáním ?prezentace=1 za adresu hlavní stránky. Pokud web používá Supabase, zachovej v config.js své připojení a nastav sdkUrl podle umístění supabase.js v repozitáři.

## Sdílený provoz přes Supabase

1. V určeném projektu Kellyxíru aplikuj obě migrace ve složce `supabase/migrations` v pořadí podle názvu. Pokud už jsou aplikované, stávající databázi a data použij dál.
2. Do `config.js` nastav **Project URL** a **Publishable key**. Při aktualizaci již připojeného webu použij své stávající hodnoty. Tajný klíč patří výhradně do prostředí Supabase.
3. V **Authentication → URL Configuration** nastav veřejnou adresu aplikace jako **Site URL** a přidej ji mezi **Redirect URLs**. Použij přesnou adresu včetně cesty k repozitáři a koncového lomítka, pokud ji web používá. Ponech vypnutou veřejnou registraci a zapnuté ověření změny e-mailu.
4. Nastav SMTP v Supabase pro pozvánky a potvrzování změny e-mailu. V šabloně pozvánky ponech odkaz `{{ .ConfirmationURL }}`. [Nastavení SMTP v Supabase](https://supabase.com/docs/guides/auth/auth-smtp)
5. Nasaď Edge Function z kořene balíčku. Ukázkové hodnoty nahraď skutečnou adresou webu a referencí projektu.

   ```sh
   supabase secrets set KELLYXIR_APP_URL=https://example.cz/kellyxir/ --project-ref KELLYXIR_PROJECT_REF
   supabase functions deploy manage-employees --project-ref KELLYXIR_PROJECT_REF --no-verify-jwt
   ```

   Funkce ověřuje přihlášení přes Supabase Auth a roli manažera v databázi.

6. Prvního manažera pozvi v **Authentication → Users**. Potom v SQL Editoru přiřaď roli účtu podle jeho adresy.

   ```sql
   insert into public.kellyxir_staff_accounts (user_id,email,full_name,role,password_ready)
   select id,lower(email),'Jméno manažera','manager',coalesce(encrypted_password,'') <> ''
   from auth.users
   where lower(email) = 'manazer@example.cz'
   on conflict (user_id) do nothing;
   ```

Po připojení Supabase dostane nový zaměstnanec pozvánku a nastaví si heslo. Účty, směny, žádosti, dostupnost, akce a uzávěrky se sdílejí přes databázi. Fotografie a dokumenty v této betě fungují v prohlížeči, který je uložil. Přenos dokumentů a fotek mezi zařízeními vyžaduje další úpravu. Pro prezentaci používej ukázkové soubory.

## Rozsah ověření

- Rozhraní pro manažera, HPP a brigádníka v Chromiu na šířkách 320, 360, 390, 414, 768, 1024 a 1440 px. Měsíční i týdenní rozpis, mobilní navigace, rozestupy a zarovnání v přehledu.
- Pirata One a Inter včetně české diakritiky v rozbaleném offline balíčku.
- Spolupráce rolí při zadání a schválení směn a žádostí, zobrazení zveřejněných akcí, potvrzení výplat, předání a kontrola uzávěrek. Schválená tržba se promítne do týdenního grafu.
- Databázové migrace, pravidla přístupu a scénáře účtů ověřené nad lokálním PostgreSQL s testovací autentizací. Zprovoznění konkrétní instance Supabase a doručování skutečných e-mailů se ověřuje na cílovém projektu.
