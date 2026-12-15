;(() => {
  const params = new URLSearchParams(location.search)

  const market = document.querySelector('.market-page')
  if (market) {
    const form = market.querySelector('.search-field')
    const input = form?.querySelector('.search-input')
    const tabs = Array.from(market.querySelectorAll('.filter-tab'))
    const cards = Array.from(market.querySelectorAll('.plugin-card'))
    const empty = market.querySelector('.market-empty')

    if (form && input) {
      let filter = params.get('filter') ?? ''
      const apply = () => {
        let query = input.value.trim().toLowerCase()
        let visible = 0
        for (const card of cards) {
          let kind = card.dataset.kind
          let lsp = card.dataset.lsp === 'true'
          let commands = card.dataset.commands === 'true'
          let show =
            (!query || card.dataset.search.includes(query)) &&
            (filter === 'languages'
              ? kind === 'Language'
              : filter === 'lsp'
                ? lsp
                : filter === 'commands'
                  ? commands
                  : true)
          card.hidden = !show
          if (show) visible++
        }
        if (empty) empty.hidden = visible > 0
        for (const tab of tabs) {
          let active = (new URL(tab.href).searchParams.get('filter') ?? '') === filter
          if (active) {
            tab.setAttribute('data-active', '')
            tab.setAttribute('aria-current', 'true')
          } else {
            tab.removeAttribute('data-active')
            tab.removeAttribute('aria-current')
          }
        }
        let next = new URLSearchParams()
        let queryValue = input.value.trim()
        if (queryValue) next.set('q', queryValue)
        if (filter) next.set('filter', filter)
        let search = next.toString()
        history.replaceState(null, '', `${location.pathname}${search ? `?${search}` : ''}`)
      }

      input.value = params.get('q') ?? input.value
      form.addEventListener('submit', (event) => {
        event.preventDefault()
        apply()
      })
      input.addEventListener('input', apply)
      for (const tab of tabs) {
        tab.addEventListener('click', (event) => {
          event.preventDefault()
          filter = new URL(tab.href).searchParams.get('filter') ?? ''
          apply()
        })
      }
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
