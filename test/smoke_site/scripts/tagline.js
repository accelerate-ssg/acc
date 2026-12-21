// The tagline is in no template: only this reads it.
export default function (page) {
  page.selectFirst("title").after(
    `<meta name="description" content="${context.brand.tagline}">`);
}
