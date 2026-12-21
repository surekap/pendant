# Website

The landing page for Chinwaggle at https://chinwaggle.com.

- This folder is the source of the site. Change the site here, not in another copy.
- It is one static page in `public/`. Vercel serves it with no build step. `vercel.json` sets clean URLs and two security headers.
- The site loads nothing from other sites. The fonts (Zilla Slab, SIL Open Font License) and the pictures are in `public/`. `public/assets/credits.json` gives the source and license of each picture (all public domain or CC0).
- The Vercel project is `chinwaggle-site`. DNS for chinwaggle.com is on Cloudflare: A `@` → 76.76.21.21 and CNAME `www` → cname.vercel-dns.com, both "DNS only".

## Deploy

Ask the owner before each deploy: the site is public.

```sh
cd website
vercel link --project chinwaggle-site   # one time on a new computer
vercel --prod
```

## Rules for the text

- Use only facts that the main README also states. Do not promise features that are not done (for example, Plaud support is "planned").
- The download links must point to the release that `docs/RELEASING.md` describes, never to a branch file or a build artifact.
- The site links to https://github.com/surekap/pendant, and the README links back to https://chinwaggle.com. Keep both links.
