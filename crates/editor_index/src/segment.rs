//! The trigram store: immutable segment files, an in-memory delta, and roaring tombstones.
//!
//! A segment maps each trigram (through an `fst` map) to a roaring bitmap of the file ids that
//! contain it. Files are never rewritten: new and changed files go into the in-memory delta,
//! which is written out as a new segment once it grows; a removed file's id goes into the
//! tombstone bitmap. A low-priority thread merges small segments into larger ones and drops
//! the tombstoned ids they held.
//!
//! The `MANIFEST` lists the live segments and the tombstone file, and is replaced by an atomic
//! rename. Nothing here is fsynced: a killed process loses at most the delta, which the index
//! rebuilds from the files table on the next start, and a damaged segment fails its checksum
//! and makes the index rebuild.
//!
//! Postings are read with positional reads rather than an mmap: the editor crates forbid
//! `unsafe`, which mapping a file needs, and a mapped file truncated underneath the process
//! would kill it with SIGBUS. The page cache keeps hot postings in memory either way; only the
//! small fst and the covered-file bitmap of each segment live on the heap.

use crate::trigram::{Trigram, TrigramQuery};
use anyhow::{Context, Result, ensure};
use roaring::RoaringBitmap;
use rustc_hash::FxHashMap;
use serde::{Deserialize, Serialize};
use std::fs::File;
use std::io::{BufWriter, Write};
use std::os::unix::fs::{FileExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock};
use xxhash_rust::xxh3::Xxh3;

/// Storage for the trigram index. [`SegmentStore`] is the implementation; the trait keeps the
/// rest of the index independent of its file format.
pub trait TextIndex: Send + Sync {
    /// Records the trigrams of `file_id` (a new id: ids are never reused).
    fn insert(&self, file_id: u32, trigrams: &[Trigram], source_bytes: u64);
    /// Forgets `file_id`.
    fn remove(&self, file_id: u32);
    /// The live files that may match `query`.
    fn candidates(&self, query: &TrigramQuery) -> Result<RoaringBitmap>;
    /// Every live file id.
    fn live_files(&self) -> RoaringBitmap;
    /// Whether the in-memory delta is big enough to write out.
    fn should_flush(&self) -> bool;
    /// Writes the in-memory delta out as a segment and persists the tombstones.
    fn flush(&self) -> Result<()>;
    /// Merges some small segments; returns whether the index changed.
    fn merge_step(&self) -> Result<bool>;
    /// Checks every segment's checksum.
    fn verify(&self) -> Result<()>;
    fn stats(&self) -> TextIndexStats;
    /// Drops everything (before a rebuild).
    fn clear(&self) -> Result<()>;
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct TextIndexStats {
    pub segments: usize,
    pub disk_bytes: u64,
    pub delta_files: u64,
    pub tombstones: u64,
}

const MAGIC: &[u8; 8] = b"PBTRI\0\0\x01";
const FOOTER_LEN: u64 = 40;
const MANIFEST: &str = "MANIFEST";
/// Write the delta out once it holds this much source text or this many files.
const FLUSH_BYTES: u64 = 32 << 20;
const FLUSH_FILES: u64 = 8192;
/// Merge once there are more segments than this.
const MAX_SEGMENTS: usize = 8;
/// How many of the smallest segments one merge step combines.
const MERGE_FAN_IN: usize = 4;

#[derive(Debug, Default, Serialize, Deserialize)]
struct Manifest {
    version: u32,
    next_segment: u64,
    segments: Vec<ManifestSegment>,
    tombstones: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct ManifestSegment {
    name: String,
    len: u64,
    checksum: u64,
}

struct DiskSegment {
    meta: ManifestSegment,
    file: File,
    fst: fst::Map<Vec<u8>>,
    covered: RoaringBitmap,
}

impl DiskSegment {
    fn open(dir: &Path, meta: &ManifestSegment) -> Result<Self> {
        let path = dir.join(&meta.name);
        let file = File::open(&path).with_context(|| format!("open {}", path.display()))?;
        let len = file.metadata()?.len();
        ensure!(
            len == meta.len,
            "{} is {len} bytes, manifest says {}",
            meta.name,
            meta.len
        );
        ensure!(len >= FOOTER_LEN, "{} is too short", meta.name);
        let mut footer = [0u8; FOOTER_LEN as usize];
        file.read_exact_at(&mut footer, len - FOOTER_LEN)?;
        ensure!(&footer[..8] == MAGIC, "{} has a bad magic", meta.name);
        let word = |i: usize| {
            u64::from_le_bytes(footer[8 + i * 8..16 + i * 8].try_into().unwrap_or([0; 8]))
        };
        let (postings_len, fst_len, covered_len, checksum) = (word(0), word(1), word(2), word(3));
        ensure!(
            postings_len + fst_len + covered_len + FOOTER_LEN == len,
            "{} has inconsistent section lengths",
            meta.name
        );
        ensure!(
            checksum == meta.checksum,
            "{} checksum differs from the manifest",
            meta.name
        );
        let mut fst_bytes = vec![0u8; usize::try_from(fst_len)?];
        file.read_exact_at(&mut fst_bytes, postings_len)?;
        let fst = fst::Map::new(fst_bytes).with_context(|| format!("{} fst", meta.name))?;
        let mut covered_bytes = vec![0u8; usize::try_from(covered_len)?];
        file.read_exact_at(&mut covered_bytes, postings_len + fst_len)?;
        let covered = RoaringBitmap::deserialize_from(&covered_bytes[..])
            .with_context(|| format!("{} covered set", meta.name))?;
        Ok(Self {
            meta: meta.clone(),
            file,
            fst,
            covered,
        })
    }

    fn postings(&self, tri: Trigram) -> Result<RoaringBitmap> {
        let Some(packed) = self.fst.get(&tri.to_be_bytes()[1..]) else {
            return Ok(RoaringBitmap::new());
        };
        let (offset, len) = (packed >> 24, packed & 0xFF_FFFF);
        let mut buf = vec![0u8; usize::try_from(len)?];
        self.file.read_exact_at(&mut buf, offset)?;
        RoaringBitmap::deserialize_from(&buf[..])
            .with_context(|| format!("{} postings", self.meta.name))
    }

    fn eval(&self, q: &TrigramQuery) -> Result<RoaringBitmap> {
        eval(q, &self.covered, &mut |t| self.postings(t))
    }

    fn verify(&self) -> Result<()> {
        let len = self.meta.len - FOOTER_LEN;
        let mut hasher = Xxh3::new();
        let mut buf = vec![0u8; 1 << 20];
        let mut pos = 0;
        while pos < len {
            let n = usize::try_from((len - pos).min(buf.len() as u64))?;
            self.file.read_exact_at(&mut buf[..n], pos)?;
            hasher.update(&buf[..n]);
            pos += n as u64;
        }
        ensure!(
            hasher.digest() == self.meta.checksum,
            "{} checksum mismatch",
            self.meta.name
        );
        Ok(())
    }
}

fn eval(
    q: &TrigramQuery,
    all: &RoaringBitmap,
    postings: &mut dyn FnMut(Trigram) -> Result<RoaringBitmap>,
) -> Result<RoaringBitmap> {
    Ok(match q {
        TrigramQuery::All => all.clone(),
        TrigramQuery::Tri(t) => postings(*t)?,
        TrigramQuery::And(parts) => {
            let mut acc: Option<RoaringBitmap> = None;
            for p in parts {
                let b = eval(p, all, postings)?;
                let next = match acc {
                    None => b,
                    Some(a) => a & b,
                };
                let empty = next.is_empty();
                acc = Some(next);
                if empty {
                    break;
                }
            }
            acc.unwrap_or_else(|| all.clone())
        }
        TrigramQuery::Or(parts) => {
            let mut acc = RoaringBitmap::new();
            for p in parts {
                acc |= eval(p, all, postings)?;
            }
            acc
        }
    })
}

#[derive(Default)]
struct MemSegment {
    postings: FxHashMap<Trigram, RoaringBitmap>,
    /// Live files held here; a removed one leaves its postings until the next flush.
    covered: RoaringBitmap,
    bytes: u64,
}

#[derive(Clone, Default)]
struct DiskState {
    segments: Vec<Arc<DiskSegment>>,
    tombstones: RoaringBitmap,
    next_segment: u64,
    tombstone_file: Option<String>,
    /// Bumped by every [`TextIndex::clear`]; a merge that started before one must not commit
    /// its result into the cleared state. Not persisted: it only orders work within a run.
    clear_epoch: u64,
}

/// A merged segment written to disk but not yet listed: what [`SegmentStore::merge_step`]
/// computes outside the writer lock before committing it.
struct PendingMerge {
    clear_epoch: u64,
    picked: Vec<Arc<DiskSegment>>,
    dead: RoaringBitmap,
    segment: Arc<DiskSegment>,
}

/// File-backed [`TextIndex`].
pub struct SegmentStore {
    dir: PathBuf,
    disk: RwLock<Arc<DiskState>>,
    mem: RwLock<MemSegment>,
    /// Held for every change to `disk` (flushes, merges, removals, clears), each of which
    /// clones the current state, edits it and publishes it.
    writer: Mutex<()>,
    flush_files: u64,
}

impl SegmentStore {
    /// Opens the store in `dir`, creating it if needed. Fails if a listed segment is missing
    /// or malformed; the caller then clears and rebuilds.
    pub fn open(dir: &Path) -> Result<Self> {
        crate::paths::create_private_dir(dir)?;
        Self::open_with(dir, true)
    }

    /// Opens an existing store without changing anything on disk (`pb query` with no server
    /// running). Flushes and merges on it are not meant to be called.
    pub fn open_read_only(dir: &Path) -> Result<Self> {
        Self::open_with(dir, false)
    }

    /// Writes the delta out after this many files (default 8192) instead.
    pub fn set_flush_files(&mut self, files: u64) {
        self.flush_files = files.max(1);
    }

    fn open_with(dir: &Path, writable: bool) -> Result<Self> {
        let manifest: Manifest = match std::fs::read(dir.join(MANIFEST)) {
            Ok(bytes) => serde_json::from_slice(&bytes).context("trigram manifest")?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Manifest {
                version: 1,
                ..Manifest::default()
            },
            Err(e) => return Err(e).context("read trigram manifest"),
        };
        ensure!(
            manifest.version == 1,
            "unknown trigram manifest version {}",
            manifest.version
        );
        let mut segments = Vec::with_capacity(manifest.segments.len());
        for meta in &manifest.segments {
            segments.push(Arc::new(DiskSegment::open(dir, meta)?));
        }
        let tombstones = match &manifest.tombstones {
            Some(name) => {
                let bytes =
                    std::fs::read(dir.join(name)).with_context(|| format!("read {name}"))?;
                RoaringBitmap::deserialize_from(&bytes[..]).context("tombstones")?
            }
            None => RoaringBitmap::new(),
        };
        // Leftovers of a write that never made it into the manifest.
        let listed: Vec<&str> = manifest
            .segments
            .iter()
            .map(|s| s.name.as_str())
            .chain(manifest.tombstones.as_deref())
            .collect();
        let entries = if writable {
            std::fs::read_dir(dir)?.flatten().collect()
        } else {
            Vec::new()
        };
        for entry in entries {
            let name = entry.file_name();
            let Some(name) = name.to_str() else { continue };
            if name != MANIFEST && !listed.contains(&name) {
                let _ = std::fs::remove_file(entry.path());
            }
        }
        Ok(Self {
            dir: dir.to_path_buf(),
            disk: RwLock::new(Arc::new(DiskState {
                segments,
                tombstones,
                next_segment: manifest.next_segment,
                tombstone_file: manifest.tombstones,
                clear_epoch: 0,
            })),
            mem: RwLock::new(MemSegment::default()),
            writer: Mutex::new(()),
            flush_files: FLUSH_FILES,
        })
    }

    fn disk(&self) -> Arc<DiskState> {
        self.disk
            .read()
            .map_or_else(|e| Arc::clone(&e.into_inner()), |g| Arc::clone(&g))
    }

    fn publish(&self, state: DiskState) {
        match self.disk.write() {
            Ok(mut g) => *g = Arc::new(state),
            Err(e) => *e.into_inner() = Arc::new(state),
        }
    }

    /// Writes a segment from `entries` (ascending trigrams) into a new file and returns its
    /// manifest entry.
    fn write_segment(
        &self,
        name: String,
        entries: &mut dyn Iterator<Item = Result<(Trigram, RoaringBitmap)>>,
        covered: &RoaringBitmap,
    ) -> Result<ManifestSegment> {
        let tmp = self.dir.join(format!("{name}.tmp"));
        let file = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp)
            .with_context(|| format!("create {}", tmp.display()))?;
        let mut out = BufWriter::with_capacity(1 << 20, file);
        let mut hasher = Xxh3::new();
        let mut fst = fst::MapBuilder::memory();
        let mut offset: u64 = 0;
        let mut buf = Vec::new();
        for entry in entries {
            let (tri, bitmap) = entry?;
            if bitmap.is_empty() {
                continue;
            }
            buf.clear();
            bitmap.serialize_into(&mut buf)?;
            let len = buf.len() as u64;
            ensure!(
                len < (1 << 24),
                "posting list for one trigram exceeds 16 MiB"
            );
            out.write_all(&buf)?;
            hasher.update(&buf);
            fst.insert(&tri.to_be_bytes()[1..], (offset << 24) | len)?;
            offset += len;
        }
        let fst_bytes = fst.into_inner()?;
        out.write_all(&fst_bytes)?;
        hasher.update(&fst_bytes);
        buf.clear();
        covered.serialize_into(&mut buf)?;
        out.write_all(&buf)?;
        hasher.update(&buf);
        let checksum = hasher.digest();
        out.write_all(MAGIC)?;
        for word in [offset, fst_bytes.len() as u64, buf.len() as u64, checksum] {
            out.write_all(&word.to_le_bytes())?;
        }
        out.flush()?;
        let len = offset + fst_bytes.len() as u64 + buf.len() as u64 + FOOTER_LEN;
        drop(out);
        std::fs::rename(&tmp, self.dir.join(&name))?;
        Ok(ManifestSegment {
            name,
            len,
            checksum,
        })
    }

    /// Picks segments to merge and writes their merge to a new file, outside the writer lock
    /// apart from naming it. `None` when there is nothing worth merging.
    fn merge_prepare(&self) -> Result<Option<PendingMerge>> {
        let start = self.disk();
        if start.segments.len() <= MAX_SEGMENTS
            && start.tombstones.len() * 4 < self.live_files().len().max(1)
        {
            return Ok(None);
        }
        let mut picked: Vec<Arc<DiskSegment>> = start.segments.clone();
        picked.sort_by_key(|s| s.meta.len);
        picked.truncate(MERGE_FAN_IN.max(2));
        if picked.len() < 2 && start.tombstones.is_empty() {
            return Ok(None);
        }
        let dead = start.tombstones.clone();
        let mut covered = RoaringBitmap::new();
        for s in &picked {
            covered |= &s.covered;
        }
        covered -= &dead;

        let name = {
            let _w = self
                .writer
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let mut state = (*self.disk()).clone();
            let name = format!("seg-{:08}.tri", state.next_segment);
            state.next_segment += 1;
            self.publish(state);
            name
        };
        // A block, so that the union stream borrowing `picked` ends before it moves.
        let meta = {
            let mut union = fst::map::OpBuilder::new();
            for s in &picked {
                union = union.add(s.fst.stream());
            }
            let mut stream = union.union();
            let mut entries = std::iter::from_fn(|| {
                use fst::Streamer;
                let (key, values) = stream.next()?;
                let tri = key.iter().fold(0u32, |acc, &b| (acc << 8) | u32::from(b));
                let mut bitmap = RoaringBitmap::new();
                for v in values {
                    match picked[v.index].postings(tri) {
                        Ok(b) => bitmap |= b,
                        Err(e) => return Some(Err(e)),
                    }
                }
                bitmap -= &dead;
                Some(Ok((tri, bitmap)))
            });
            self.write_segment(name, &mut entries, &covered)?
        };
        let segment = Arc::new(DiskSegment::open(&self.dir, &meta)?);
        Ok(Some(PendingMerge {
            // `start`'s epoch, not the fresher read taken to name the file: `picked` comes from
            // `start`, so a clear between the two must still discard this merge.
            clear_epoch: start.clear_epoch,
            picked,
            dead,
            segment,
        }))
    }

    /// Lists a prepared merge in place of the segments it replaces. A [`TextIndex::clear`]
    /// since [`Self::merge_prepare`] read the state discards it instead: committing it would
    /// bring back the files the clear dropped.
    fn merge_commit(&self, pending: PendingMerge) -> Result<bool> {
        let PendingMerge {
            clear_epoch,
            picked,
            dead,
            segment,
        } = pending;
        let _w = self
            .writer
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut state = (*self.disk()).clone();
        if state.clear_epoch != clear_epoch {
            let _ = std::fs::remove_file(self.dir.join(&segment.meta.name));
            return Ok(false);
        }
        let picked_names: Vec<&str> = picked.iter().map(|s| s.meta.name.as_str()).collect();
        state
            .segments
            .retain(|s| !picked_names.contains(&s.meta.name.as_str()));
        state.segments.push(segment);
        let mut merged_ids = RoaringBitmap::new();
        for s in &picked {
            merged_ids |= &s.covered;
        }
        state.tombstones -= &(&dead & &merged_ids);
        self.commit(state)?;
        for s in &picked {
            let _ = std::fs::remove_file(self.dir.join(&s.meta.name));
        }
        Ok(true)
    }

    /// Persists `state`'s segment list and tombstones, then publishes it to readers.
    fn commit(&self, mut state: DiskState) -> Result<()> {
        let old_tombstones = state.tombstone_file.take();
        let tombstone_file = if state.tombstones.is_empty() {
            None
        } else {
            let name = format!("tomb-{:08}.bin", state.next_segment);
            state.next_segment += 1;
            let mut bytes = Vec::new();
            state.tombstones.serialize_into(&mut bytes)?;
            write_private(&self.dir.join(&name), &bytes)?;
            Some(name)
        };
        let manifest = Manifest {
            version: 1,
            next_segment: state.next_segment,
            segments: state.segments.iter().map(|s| s.meta.clone()).collect(),
            tombstones: tombstone_file.clone(),
        };
        let tmp = self.dir.join(format!("{MANIFEST}.tmp"));
        write_private(&tmp, &serde_json::to_vec(&manifest)?)?;
        std::fs::rename(&tmp, self.dir.join(MANIFEST))?;
        if let Some(old) = old_tombstones
            && Some(&old) != tombstone_file.as_ref()
        {
            let _ = std::fs::remove_file(self.dir.join(old));
        }
        state.tombstone_file = tombstone_file;
        self.publish(state);
        Ok(())
    }
}

fn write_private(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut f = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(path)
        .with_context(|| format!("create {}", path.display()))?;
    f.write_all(bytes)?;
    Ok(())
}

impl TextIndex for SegmentStore {
    fn insert(&self, file_id: u32, trigrams: &[Trigram], source_bytes: u64) {
        let mut mem = self
            .mem
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        for &t in trigrams {
            mem.postings.entry(t).or_default().insert(file_id);
        }
        mem.covered.insert(file_id);
        mem.bytes += source_bytes;
    }

    fn remove(&self, file_id: u32) {
        {
            let mut mem = self
                .mem
                .write()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if mem.covered.remove(file_id) {
                return;
            }
        }
        // Taken only after the `mem` guard above is dropped: `flush` takes `mem` while it
        // holds `writer`, so the other order would deadlock against it.
        //
        // Every change to the disk state is a clone, edit and publish under `writer`: without
        // it, a merge committing in between would be undone by this publish (its segment
        // dropped, the files it replaced listed again after their unlinking).
        let _w = self
            .writer
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut state = (*self.disk()).clone();
        if state.segments.iter().any(|s| s.covered.contains(file_id))
            && state.tombstones.insert(file_id)
        {
            self.publish(state);
        }
    }

    fn candidates(&self, query: &TrigramQuery) -> Result<RoaringBitmap> {
        let disk = self.disk();
        let mut out = RoaringBitmap::new();
        for seg in &disk.segments {
            out |= seg.eval(query)?;
        }
        out -= &disk.tombstones;
        let mem = self
            .mem
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let empty = RoaringBitmap::new();
        let mut from_mem = eval(query, &mem.covered, &mut |t| {
            Ok(mem.postings.get(&t).unwrap_or(&empty).clone())
        })?;
        from_mem &= &mem.covered;
        out |= from_mem;
        Ok(out)
    }

    fn live_files(&self) -> RoaringBitmap {
        let disk = self.disk();
        let mut out = RoaringBitmap::new();
        for seg in &disk.segments {
            out |= &seg.covered;
        }
        out -= &disk.tombstones;
        let mem = self
            .mem
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        out |= &mem.covered;
        out
    }

    fn should_flush(&self) -> bool {
        let mem = self
            .mem
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        mem.bytes >= FLUSH_BYTES || mem.covered.len() >= self.flush_files
    }

    fn flush(&self) -> Result<()> {
        let _writer = self
            .writer
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut state = (*self.disk()).clone();
        let segment = {
            // Inserts come from the thread that flushes, so holding the read lock only keeps
            // concurrent queries consistent.
            let mem = self
                .mem
                .read()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if mem.covered.is_empty() {
                None
            } else {
                let mut keys: Vec<Trigram> = mem.postings.keys().copied().collect();
                keys.sort_unstable();
                let name = format!("seg-{:08}.tri", state.next_segment);
                state.next_segment += 1;
                let covered = mem.covered.clone();
                let mut entries = keys.into_iter().map(|k| {
                    let b = mem.postings.get(&k).cloned().unwrap_or_default();
                    Ok((k, b & &covered))
                });
                let meta = self.write_segment(name, &mut entries, &covered)?;
                Some(Arc::new(DiskSegment::open(&self.dir, &meta)?))
            }
        };
        let added = segment.is_some();
        if let Some(seg) = segment {
            state.segments.push(seg);
        }
        self.commit(state)?;
        if added {
            *self
                .mem
                .write()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = MemSegment::default();
        }
        Ok(())
    }

    fn merge_step(&self) -> Result<bool> {
        match self.merge_prepare()? {
            Some(pending) => self.merge_commit(pending),
            None => Ok(false),
        }
    }

    fn verify(&self) -> Result<()> {
        for seg in &self.disk().segments {
            seg.verify()?;
        }
        Ok(())
    }

    fn stats(&self) -> TextIndexStats {
        let disk = self.disk();
        let mem = self
            .mem
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        TextIndexStats {
            segments: disk.segments.len(),
            disk_bytes: disk.segments.iter().map(|s| s.meta.len).sum(),
            delta_files: mem.covered.len(),
            tombstones: disk.tombstones.len(),
        }
    }

    fn clear(&self) -> Result<()> {
        let _w = self
            .writer
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let old = self.disk();
        self.commit(DiskState {
            next_segment: old.next_segment,
            clear_epoch: old.clear_epoch + 1,
            // So that `commit` unlinks the pre-clear tombstone file rather than leaving it to
            // the next open's sweep.
            tombstone_file: old.tombstone_file.clone(),
            ..DiskState::default()
        })?;
        for s in &old.segments {
            let _ = std::fs::remove_file(self.dir.join(&s.meta.name));
        }
        *self
            .mem
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = MemSegment::default();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::trigram::TrigramScratch;

    fn add(store: &SegmentStore, id: u32, text: &str) {
        let mut s = TrigramScratch::default();
        store.insert(id, s.extract(text.as_bytes()), text.len() as u64);
    }

    fn ids(b: RoaringBitmap) -> Vec<u32> {
        b.iter().collect()
    }

    #[test]
    fn delta_segments_tombstones_and_merges_agree() {
        let dir = tempfile::tempdir().unwrap();
        let store = SegmentStore::open(dir.path()).unwrap();
        let q = TrigramQuery::literal("parse_config");
        add(&store, 1, "fn parse_config() {}");
        add(&store, 2, "fn other() {}");
        assert_eq!(ids(store.candidates(&q).unwrap()), vec![1]);
        store.flush().unwrap();
        add(&store, 3, "let x = parse_config();");
        assert_eq!(ids(store.candidates(&q).unwrap()), vec![1, 3]);
        store.remove(1);
        store.remove(3);
        assert!(ids(store.candidates(&q).unwrap()).is_empty());
        store.flush().unwrap();
        for id in 10..30 {
            add(&store, id, &format!("call parse_config {id}"));
            store.flush().unwrap();
        }
        let before = ids(store.candidates(&q).unwrap());
        assert_eq!(before, (10..30).collect::<Vec<_>>());
        while store.merge_step().unwrap() {}
        assert!(store.stats().segments <= MAX_SEGMENTS);
        assert_eq!(ids(store.candidates(&q).unwrap()), before);
        store.verify().unwrap();

        // Reopening sees the same state, and the merge dropped the dead id 1.
        drop(store);
        let store = SegmentStore::open(dir.path()).unwrap();
        assert_eq!(ids(store.candidates(&q).unwrap()), before);
        assert!(!store.live_files().contains(1));
        assert_eq!(store.live_files().len(), 21);
    }

    /// Removals on the writer thread while the merger commits merges: no removal may undo a
    /// merge (and send `next_segment` backwards), and no merge may lose a removal.
    #[test]
    fn removals_during_merges_lose_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(SegmentStore::open(dir.path()).unwrap());
        let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let merger = {
            let (store, stop) = (Arc::clone(&store), Arc::clone(&stop));
            std::thread::spawn(move || {
                while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                    store.merge_step().unwrap();
                }
            })
        };
        let q = TrigramQuery::literal("shared_text");
        let mut live = std::collections::BTreeSet::new();
        for round in 0..400u32 {
            for k in 0..3 {
                let id = round * 3 + k;
                add(&store, id, &format!("fn shared_text_{id}() {{}}"));
                live.insert(id);
            }
            store.flush().unwrap();
            // Remove a file that is on disk by now.
            if round >= 2 {
                let gone = (round - 2) * 3 + round % 3;
                store.remove(gone);
                live.remove(&gone);
            }
        }
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        merger.join().unwrap();
        store.flush().unwrap();
        let want: Vec<u32> = live.iter().copied().collect();
        assert_eq!(ids(store.candidates(&q).unwrap()), want);
        drop(store);
        let store = SegmentStore::open(dir.path()).expect("the manifest lists only live segments");
        assert_eq!(ids(store.candidates(&q).unwrap()), want);
        store.verify().unwrap();
    }

    /// A merge prepared before a clear (the rebuild path) is dropped, not committed into the
    /// cleared state where it would bring back the files the clear forgot.
    #[test]
    fn a_merge_started_before_a_clear_is_discarded() {
        let dir = tempfile::tempdir().unwrap();
        let store = SegmentStore::open(dir.path()).unwrap();
        for id in 0..=MAX_SEGMENTS as u32 {
            add(&store, id, &format!("fn before_clear_{id}() {{}}"));
            store.flush().unwrap();
        }
        let pending = store
            .merge_prepare()
            .unwrap()
            .expect("enough segments to merge");
        let name = pending.segment.meta.name.clone();
        store.clear().unwrap();
        assert!(!store.merge_commit(pending).unwrap());
        assert!(store.live_files().is_empty());
        assert_eq!(store.stats().segments, 0);
        assert!(
            !dir.path().join(&name).exists(),
            "the discarded segment is unlinked"
        );
        drop(store);
        let store = SegmentStore::open(dir.path()).unwrap();
        assert!(store.live_files().is_empty());

        // The clear raised the epoch rather than resetting it: merges after it still commit.
        for id in 0..=MAX_SEGMENTS as u32 {
            add(&store, id, &format!("fn after_clear_{id}() {{}}"));
            store.flush().unwrap();
        }
        let pending = store
            .merge_prepare()
            .unwrap()
            .expect("enough segments to merge");
        let name = pending.segment.meta.name.clone();
        assert!(store.merge_commit(pending).unwrap());
        assert!(store.disk().segments.iter().any(|s| s.meta.name == name));
    }

    #[test]
    fn a_clear_unlinks_the_tombstone_file() {
        let dir = tempfile::tempdir().unwrap();
        let store = SegmentStore::open(dir.path()).unwrap();
        add(&store, 1, "fn tombstoned() {}");
        store.flush().unwrap();
        store.remove(1);
        store.flush().unwrap();
        let tomb = store
            .disk()
            .tombstone_file
            .clone()
            .expect("a tombstone file");
        assert!(dir.path().join(&tomb).exists());
        store.clear().unwrap();
        assert!(!dir.path().join(&tomb).exists());
    }

    #[test]
    fn a_damaged_segment_fails_to_open() {
        let dir = tempfile::tempdir().unwrap();
        let store = SegmentStore::open(dir.path()).unwrap();
        add(&store, 1, "hello world");
        store.flush().unwrap();
        drop(store);
        let seg = std::fs::read_dir(dir.path())
            .unwrap()
            .flatten()
            .find(|e| e.file_name().to_string_lossy().starts_with("seg-"))
            .unwrap()
            .path();
        let mut bytes = std::fs::read(&seg).unwrap();
        let n = bytes.len();
        bytes[n - 10] ^= 0xFF;
        std::fs::write(&seg, &bytes).unwrap();
        assert!(SegmentStore::open(dir.path()).is_err());
    }
}
