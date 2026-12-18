;(() => {
  const params = new URLSearchParams(location.search)

  const market = document.querySelector('.market-page')
  if (market) {
    const form = market.querySelector('.side-search')
    const input = form?.querySelector('.side-search-input')
    const sections = Array.from(market.querySelectorAll('.market-section'))
    const empty = market.querySelector('.market-empty')
    const navItems = new Map(
      Array.from(market.querySelectorAll('.docs-nav [data-section]'), (item) => [item.dataset.section, item]),
    )

    if (form && input) {
      const apply = () => {
        let query = input.value.trim().toLowerCase()
        let visible = 0
        for (const section of sections) {
          let shown = 0
          for (const card of section.querySelectorAll('.plugin-card')) {
            card.hidden = query !== '' && !card.dataset.search.includes(query)
            if (!card.hidden) shown++
          }
          // Empty categories keep their heading until a search is running.
          section.hidden = query !== '' && shown === 0
          let navItem = navItems.get(section.id)
          if (navItem) navItem.hidden = section.hidden
          visible += shown
        }
        if (empty) empty.hidden = query === '' || visible > 0
        let queryValue = input.value.trim()
        history.replaceState(
          null,
          '',
          `${location.pathname}${queryValue ? `?q=${encodeURIComponent(queryValue)}` : ''}${location.hash}`,
        )
      }

      input.value = params.get('q') ?? input.value
      form.addEventListener('submit', (event) => {
        event.preventDefault()
        apply()
      })
      input.addEventListener('input', apply)
      apply()
    }
  }

  const docsArticle = document.querySelector('.doc-article[data-docs-index]')
  const searchForm = document.querySelector('.side-search')
  if (docsArticle && searchForm) {
    const input = searchForm.querySelector('input[name="q"]')
    const query = (params.get('q') ?? '').trim()
    if (input && query) {
      input.value = query
      let docs = []
      try {
        docs = JSON.parse(searchForm.dataset.docs ?? '[]')
      } catch {}
      let needle = query.toLowerCase()
      let matches = docs.filter((doc) =>
        [doc.title, doc.blurb].some((value) => value.toLowerCase().includes(needle)),
      )
      let action = searchForm.getAttribute('action') ?? ''

      let results = document.createElement('div')
      results.className = 'search-results'
      let eyebrow = document.createElement('p')
      eyebrow.className = 'eyebrow'
      eyebrow.textContent = 'Search'
      let heading = document.createElement('h1')
      heading.textContent = `Results for “${query}”`
      results.append(eyebrow, heading)

      if (matches.length > 0) {
        let list = document.createElement('ul')
        list.className = 'search-result-list'
        for (const doc of matches) {
          let item = document.createElement('li')
          let link = document.createElement('a')
          link.className = 'search-result'
          link.href = `${action}/${doc.slug}`
          let title = document.createElement('span')
          title.className = 'search-result-title'
          title.textContent = doc.title
          let blurb = document.createElement('span')
          blurb.className = 'search-result-blurb'
          blurb.textContent = doc.blurb
          link.append(title, blurb)
          item.append(link)
          list.append(item)
        }
        results.append(list)
      } else {
        let empty = document.createElement('p')
        empty.className = 'search-empty'
        empty.append('No reference page matches. Try ')
        let home = document.createElement('a')
        home.href = action
        home.textContent = 'the manual'
        let extensions = document.createElement('a')
        extensions.href = action.replace(/\/docs$/, '/extensions')
        extensions.textContent = 'Extensions'
        empty.append(home, ' or ', extensions, '.')
        results.append(empty)
      }
      docsArticle.replaceChildren(results)
    }
  }
})()
