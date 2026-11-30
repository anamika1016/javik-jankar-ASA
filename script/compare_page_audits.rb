# ruby script/compare_page_audits.rb before.json after.json
require "json"
abort "Provide before.json and after.json" unless ARGV.length == 2
before, after = ARGV.map { |path| JSON.parse(File.read(path)).fetch("pages") }
identity = ->(page) { [page.fetch("path"), page.fetch("pass")] }
baseline = before.to_h { |page| [identity.call(page), page] }
raise "Page sets differ" unless baseline.keys.sort == after.map(&identity).sort
fields = %w[status visible_sha256 controls_sha256 browser_data_sha256 navigation_sha256 export_sha256 export_rows]
comparisons = after.map do |page|
  previous = baseline.fetch(identity.call(page))
  { path: page["path"], pass: page["pass"], before_ms: previous["milliseconds"], after_ms: page["milliseconds"],
    before_allocations: previous["allocations"], after_allocations: page["allocations"],
    differences: fields.select { |field| previous[field] != page[field] } }
end
puts JSON.pretty_generate(comparisons)
abort "Page/export behaviour differs" if comparisons.any? { |row| row[:differences].any? }
