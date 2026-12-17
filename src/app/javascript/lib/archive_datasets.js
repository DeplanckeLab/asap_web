// Choices offered for the members of an archive in the project form. 10x / Matrix Market triplets
// (e.g. GEO RAW.tar: GSM1_Rep1_matrix.mtx.gz + GSM1_Rep1_barcodes.tsv.gz + GSM1_Rep1_features.tsv.gz)
// become one MTX dataset each, chosen through its matrix member; their barcodes / features files are
// not offered. Any other member stays a choice of its own.

function memberName(entry) {
  return (entry?.filename || entry?.path || entry || "").toString()
}

function splitPath(path) {
  const slash = path.lastIndexOf("/")
  return slash >= 0 ? [path.slice(0, slash), path.slice(slash + 1)] : ["", path]
}

// "GSM1_Rep1_barcodes.tsv.gz" -> { role: "barcodes", stem: "gsm1_rep1", label: "GSM1_Rep1" }
// (same roles and stems as ExternalCatalog::FormatPriority.mtx_companion_role / mtx_companion_stem).
export function mtxMemberRole(path) {
  const [, base] = splitPath(path.toString())
  const bare = base.replace(/\.(gz|bz2|xz)$/i, "")
  const rules = [
    ["matrix", /\.mtx$/i, /[._-]?matrix\.mtx$|\.mtx$/i],
    ["barcodes", /^(.*[._-])?barcodes?\.(tsv|csv)$/i, /[._-]?barcodes?\.(tsv|csv)$/i],
    ["features", /^(.*[._-])?(features?|genes)\.(tsv|csv)$/i, /[._-]?(features?|genes)\.(tsv|csv)$/i]
  ]
  for (const [role, match, strip] of rules) {
    if (match.test(bare)) {
      const label = bare.replace(strip, "")
      return { role, stem: label.toLowerCase(), label }
    }
  }
  return null
}

// [{ index, filename, label, kind: "mtx" | "file" }]: index is the member's position in listFiles,
// filename the member to preparse (the matrix of an MTX dataset).
export function archiveChoices(listFiles) {
  const members = Array.from(listFiles || []).map((entry, index) => ({ index, filename: memberName(entry) }))
    .filter((m) => m.filename && !m.filename.endsWith("/"))

  const groups = new Map()
  members.forEach((m) => {
    const info = mtxMemberRole(m.filename)
    if (!info) return
    const [dir] = splitPath(m.filename)
    const key = `${dir}\u0000${info.stem}`
    if (!groups.has(key)) groups.set(key, { dir, label: info.label })
    const group = groups.get(key)
    if (!group[info.role]) group[info.role] = m
  })

  const inDataset = new Set()
  const datasetByMatrix = new Map()
  groups.forEach((g) => {
    if (!(g.matrix && g.barcodes && g.features)) return
    ;[g.matrix, g.barcodes, g.features].forEach((m) => inDataset.add(m.index))
    const name = g.label || g.dir.split("/").pop() || splitPath(g.matrix.filename)[1]
    datasetByMatrix.set(g.matrix.index, g.dir && g.label ? `${g.dir}/${g.label}` : name)
  })

  return members.flatMap((m) => {
    if (datasetByMatrix.has(m.index)) {
      return [{ index: m.index, filename: m.filename, label: datasetByMatrix.get(m.index), kind: "mtx" }]
    }
    if (inDataset.has(m.index)) return []
    return [{ index: m.index, filename: m.filename, label: m.filename, kind: "file" }]
  })
}
