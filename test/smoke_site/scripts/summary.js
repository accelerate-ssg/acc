const titles = context.posts.map(({ title }) => title);
context.summary = `${titles.length} posts: ${titles.join(", ")}`;
