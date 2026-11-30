//! Notplayer plans on the host, over the chunks the proxy stores, off the network thread.
//!
//! In the game, the planner (`shared::nav`) reads the engine's pathfinding grid, which exists only
//! near the camera. On the host the proxy keeps every chunk of the explored world, so a plan made
//! here can cross the whole stage.
//!
//! The chunks belong to the network thread. It keeps `NavCells`: a copy of the world as planner
//! cells, which it makes again for each chunk that changes, within a time limit each pass. A cell
//! follows the engine's rule: 4 x 4 px, solid when at least one of its pixels is solid. The plan
//! thread (`PlanThread`) reads that copy and sends each plan back to the network thread.

use std::cell::RefCell;
use std::hash::{Hash, Hasher};
use std::sync::{Arc, RwLock};
use std::thread;
use std::time::{Duration, Instant};

use crossbeam::channel::{Receiver, Sender, unbounded};
use rustc_hash::{FxHashMap, FxHashSet};
use shared::nav::{CELL, Cell, NavMap, Planner, Terrain, plan_text};
use tracing::info;

use super::world_model::{
    CHUNK_SIZE, ChunkCoord, ChunkData,
    chunk::{Chunk, PixelFlags},
};
use crate::net::omni::OmniPeerId;
use crate::net::{CellType, LiquidType};

const CHUNK: i32 = CHUNK_SIZE as i32;
/// Cells along a side of a chunk.
const CHUNK_CELLS: i32 = CHUNK / CELL;
const CHUNK_CELL_COUNT: usize = (CHUNK_CELLS * CHUNK_CELLS) as usize;

/// A cell is unknown when more of its pixels than this are unknown: the chunk was never seen
/// whole.
const MAX_UNKNOWN_PIXELS: u32 = 8;

/// The most time one pass of the network loop spends on making cells.
const REFRESH_BUDGET: Duration = Duration::from_millis(1);
/// A chunk's cells are made again at most this often. Live chunks change every frame where
/// liquid or sand moves; a plan does not need them that fresh.
const REFRESH_INTERVAL: Duration = Duration::from_millis(250);

/// The material table of `WorldManager`: durability, hardness, cell type and colour by id.
pub(crate) type Materials = FxHashMap<u16, (u32, u32, CellType, u32)>;

/// The cells of a chunk, and their version: a number not used for any other cells of any chunk,
/// so a plan's `NavMap` can see that a chunk changed without looking at its cells.
pub(crate) type VersionedCells = (u64, Arc<[Cell]>);

/// The cells of the chunks, shared by the network thread, which writes them, and the plan thread.
pub(crate) type SharedCells = Arc<RwLock<FxHashMap<ChunkCoord, VersionedCells>>>;

/// What a pixel is, for the cells.
#[derive(Clone, Copy, PartialEq)]
enum Pixel {
    Open,
    Solid,
    Liquid,
    Harmful,
    Unknown,
}

fn pixel_kind(flags: PixelFlags, material: u16, materials: &Materials) -> Pixel {
    if flags == PixelFlags::Unknown {
        return Pixel::Unknown;
    }
    // Air. Box2D bodies are also sent as air, which suits them: they move or break.
    if material == 0 {
        return Pixel::Open;
    }
    match materials.get(&material).map(|stats| &stats.2) {
        Some(CellType::Gas) => Pixel::Open,
        Some(CellType::Fire) => Pixel::Harmful,
        Some(CellType::Liquid(LiquidType::Liquid)) => Pixel::Liquid,
        Some(
            CellType::Solid
            | CellType::Liquid(LiquidType::Static)
            | CellType::Liquid(LiquidType::Sand),
        ) => Pixel::Solid,
        Some(CellType::Invalid) | None => Pixel::Unknown,
    }
}

/// Puts the pixels of one chunk together into cells.
struct CellCounter {
    solid: [bool; CHUNK_CELL_COUNT],
    liquid: [bool; CHUNK_CELL_COUNT],
    harmful: [bool; CHUNK_CELL_COUNT],
    unknown: [u32; CHUNK_CELL_COUNT],
}

impl CellCounter {
    fn new() -> Self {
        Self {
            solid: [false; CHUNK_CELL_COUNT],
            liquid: [false; CHUNK_CELL_COUNT],
            harmful: [false; CHUNK_CELL_COUNT],
            unknown: [0; CHUNK_CELL_COUNT],
        }
    }

    /// Pixels `from..to` of the chunk, row by row, are of one kind.
    fn add(&mut self, from: usize, to: usize, kind: Pixel) {
        if kind == Pixel::Open {
            return;
        }
        for index in from..to {
            let x = index as i32 % CHUNK / CELL;
            let y = index as i32 / CHUNK / CELL;
            let cell = (y * CHUNK_CELLS + x) as usize;
            match kind {
                Pixel::Solid => self.solid[cell] = true,
                Pixel::Liquid => self.liquid[cell] = true,
                Pixel::Harmful => self.harmful[cell] = true,
                Pixel::Unknown => self.unknown[cell] += 1,
                Pixel::Open => {}
            }
        }
    }

    fn cells(&self) -> Arc<[Cell]> {
        (0..CHUNK_CELL_COUNT)
            .map(|cell| {
                if self.solid[cell] {
                    Cell::Solid
                } else if self.unknown[cell] > MAX_UNKNOWN_PIXELS {
                    Cell::Unknown
                } else if self.harmful[cell] {
                    Cell::Harmful
                } else if self.liquid[cell] {
                    Cell::Liquid
                } else {
                    Cell::Open
                }
            })
            .collect()
    }
}

/// The cells of a stored chunk.
fn stored_cells(data: &ChunkData, materials: &Materials) -> Arc<[Cell]> {
    let mut counter = CellCounter::new();
    let mut offset = 0;
    for (length, pixel) in data.pixel_runs() {
        let end = (offset + length).min(CHUNK_SIZE * CHUNK_SIZE);
        counter.add(
            offset,
            end,
            pixel_kind(pixel.flags, pixel.material, materials),
        );
        offset = end;
    }
    counter.cells()
}

/// The cells of a live chunk of a world model.
fn live_cells(chunk: &Chunk, materials: &Materials) -> Arc<[Cell]> {
    let mut counter = CellCounter::new();
    // Neighbouring pixels are mostly of one material, so the kind is looked up once for a run.
    let mut run_start = 0;
    let mut run_pixel = chunk.pixel(0);
    for offset in 1..=CHUNK_SIZE * CHUNK_SIZE {
        let pixel = if offset < CHUNK_SIZE * CHUNK_SIZE {
            Some(chunk.pixel(offset))
        } else {
            None
        };
        if pixel != Some(run_pixel) {
            let kind = pixel_kind(run_pixel.flags, run_pixel.material, materials);
            counter.add(run_start, offset, kind);
            if let Some(pixel) = pixel {
                run_start = offset;
                run_pixel = pixel;
            }
        }
    }
    counter.cells()
}

/// Where the newest terrain of a chunk is.
pub(crate) enum ChunkSource<'a> {
    Live(&'a Chunk),
    Stored(&'a ChunkData),
    Missing,
}

/// The host's copy of the world as planner cells; see the module notes.
#[derive(Default)]
pub(crate) struct NavCells {
    shared: SharedCells,
    /// Chunks whose cells must be made again.
    pending: FxHashSet<ChunkCoord>,
    /// When each chunk's cells were made last.
    made: FxHashMap<ChunkCoord, Instant>,
    /// The size of the material table when the cells were made: the cells are made again for
    /// every chunk when it changes, as the table comes from the game after the chunks.
    materials: usize,
    /// The version of the cells made last.
    version: u64,
}

impl NavCells {
    pub(crate) fn shared(&self) -> SharedCells {
        self.shared.clone()
    }

    /// The cells of these chunks must be made again.
    pub(crate) fn mark(&mut self, chunks: impl IntoIterator<Item = ChunkCoord>) {
        self.pending.extend(chunks);
    }

    /// Whether the material table changed since the cells were made; then every chunk must be
    /// marked.
    pub(crate) fn materials_changed(&mut self, materials: &Materials) -> bool {
        let changed = materials.len() != self.materials;
        self.materials = materials.len();
        changed
    }

    /// Make the cells of marked chunks, within `REFRESH_BUDGET`. A chunk made less than
    /// `REFRESH_INTERVAL` ago waits for a later pass.
    pub(crate) fn refresh<'a>(
        &mut self,
        materials: &Materials,
        source: impl Fn(ChunkCoord) -> ChunkSource<'a>,
    ) {
        if self.pending.is_empty() {
            return;
        }
        let started = Instant::now();
        let mut done = Vec::new();
        for &coord in &self.pending {
            if started.elapsed() >= REFRESH_BUDGET {
                break;
            }
            if self
                .made
                .get(&coord)
                .is_some_and(|made| started.duration_since(*made) < REFRESH_INTERVAL)
            {
                continue;
            }
            let cells = match source(coord) {
                ChunkSource::Live(chunk) => Some(live_cells(chunk, materials)),
                ChunkSource::Stored(data) => Some(stored_cells(data, materials)),
                ChunkSource::Missing => None,
            };
            done.push((coord, cells));
        }
        if done.is_empty() {
            return;
        }
        let mut shared = self.shared.write().unwrap();
        for (coord, cells) in done {
            self.pending.remove(&coord);
            self.made.insert(coord, started);
            match cells {
                Some(cells) => {
                    self.version += 1;
                    shared.insert(coord, (self.version, cells))
                }
                None => shared.remove(&coord),
            };
        }
    }
}

/// Terrain read from the shared cells as the planner reaches it, for the length of one plan. A
/// chunk is read once, so the plan sees each chunk as it was when it first came to it.
pub(crate) struct StoredTerrain<'a> {
    shared: &'a SharedCells,
    /// The cells of each chunk read so far, or None for a chunk the host does not have.
    loaded: RefCell<Vec<Option<VersionedCells>>>,
    /// The place in `loaded` of each chunk read so far.
    index: RefCell<FxHashMap<ChunkCoord, usize>>,
    /// The chunk looked up last and its place in `loaded`, as most lookups fall in the same
    /// chunk. A place, not the cells, so a lookup copies no `Arc`.
    last: std::cell::Cell<Option<(ChunkCoord, usize)>>,
}

impl<'a> StoredTerrain<'a> {
    pub(crate) fn new(shared: &'a SharedCells) -> Self {
        Self {
            shared,
            loaded: RefCell::default(),
            index: RefCell::default(),
            last: std::cell::Cell::new(None),
        }
    }

    /// The place of a chunk in `loaded`.
    fn place(&self, coord: ChunkCoord) -> usize {
        if let Some((last, place)) = self.last.get()
            && last == coord
        {
            return place;
        }
        let place = *self.index.borrow_mut().entry(coord).or_insert_with(|| {
            let mut loaded = self.loaded.borrow_mut();
            loaded.push(self.shared.read().unwrap().get(&coord).cloned());
            loaded.len() - 1
        });
        self.last.set(Some((coord, place)));
        place
    }

    /// Chunks read so far.
    fn chunks_read(&self) -> usize {
        self.loaded.borrow().len()
    }
}

impl Terrain for StoredTerrain<'_> {
    fn cell(&self, cx: i32, cy: i32) -> Cell {
        let coord = ChunkCoord(cx.div_euclid(CHUNK_CELLS), cy.div_euclid(CHUNK_CELLS));
        let place = self.place(coord);
        match &self.loaded.borrow()[place] {
            Some((_, cells)) => {
                let index = cy.rem_euclid(CHUNK_CELLS) * CHUNK_CELLS + cx.rem_euclid(CHUNK_CELLS);
                cells[index as usize]
            }
            None => Cell::Unknown,
        }
    }

    /// Each row of the rectangle is copied in pieces, one for each chunk it crosses.
    fn read_rect(&self, cx: i32, cy: i32, width: usize, height: usize, out: &mut [Cell]) {
        for row in 0..height {
            let y = cy + row as i32;
            let chunk_y = y.div_euclid(CHUNK_CELLS);
            let row_start = (y.rem_euclid(CHUNK_CELLS) * CHUNK_CELLS) as usize;
            let mut column = 0;
            while column < width {
                let x = cx + column as i32;
                let in_chunk = x.rem_euclid(CHUNK_CELLS) as usize;
                let piece = (CHUNK_CELLS as usize - in_chunk).min(width - column);
                let place = self.place(ChunkCoord(x.div_euclid(CHUNK_CELLS), chunk_y));
                let target = &mut out[row * width + column..row * width + column + piece];
                match &self.loaded.borrow()[place] {
                    Some((_, cells)) => target.copy_from_slice(
                        &cells[row_start + in_chunk..row_start + in_chunk + piece],
                    ),
                    None => target.fill(Cell::Unknown),
                }
                column += piece;
            }
        }
    }

    /// The versions of the chunks the rectangle touches, hashed together.
    fn stamp(&self, cx: i32, cy: i32, width: usize, height: usize) -> Option<u64> {
        let mut hasher = rustc_hash::FxHasher::default();
        let (last_x, last_y) = (cx + width as i32 - 1, cy + height as i32 - 1);
        for chunk_y in cy.div_euclid(CHUNK_CELLS)..=last_y.div_euclid(CHUNK_CELLS) {
            for chunk_x in cx.div_euclid(CHUNK_CELLS)..=last_x.div_euclid(CHUNK_CELLS) {
                let place = self.place(ChunkCoord(chunk_x, chunk_y));
                // 0 for a chunk the host does not have; versions count from 1.
                let version = self.loaded.borrow()[place]
                    .as_ref()
                    .map_or(0, |(version, _)| *version);
                (chunk_x, chunk_y, version).hash(&mut hasher);
            }
        }
        Some(hasher.finish())
    }
}

/// A plan a peer asked for; see `NetMsg::PathRequest`.
pub(crate) struct PlanJob {
    pub(crate) peer: OmniPeerId,
    pub(crate) id: u32,
    pub(crate) start: (f32, f32),
    pub(crate) goal: (f32, f32),
    pub(crate) fuel: f32,
    pub(crate) asked: Instant,
}

/// A plan made: the text of `plan_text` for the peer that asked.
pub(crate) struct PlanDone {
    pub(crate) peer: OmniPeerId,
    pub(crate) id: u32,
    pub(crate) plan: String,
}

/// A map larger than this many tiles (up to about 25 KB each) is started again.
const MAX_MAP_TILES: usize = 12_000;

/// A plan over the shared cells, as the text of `plan_text`, and the chunks it read.
fn make_plan(shared: &SharedCells, map: &mut NavMap, job: &PlanJob) -> (String, usize) {
    let called = Instant::now();
    let terrain = StoredTerrain::new(shared);
    let mut planner = Planner::new(&terrain, map);
    let plan = planner.plan(job.start, job.goal, job.fuel);
    let text = plan_text(&plan, Duration::ZERO, called.elapsed());
    (text, terrain.chunks_read())
}

/// The thread that makes the host's plans. It stops when the network thread drops it.
pub(crate) struct PlanThread {
    jobs: Sender<PlanJob>,
    done: Receiver<PlanDone>,
}

impl PlanThread {
    pub(crate) fn start(shared: SharedCells) -> Self {
        let (jobs, job_queue) = unbounded::<PlanJob>();
        let (done_queue, done) = unbounded();
        thread::Builder::new()
            .name("notplayer plans".into())
            .spawn(move || {
                // What the plan thread learned of the world. It checks its tiles against the
                // shared cells in each plan.
                let mut map = NavMap::for_player();
                while let Ok(first) = job_queue.recv() {
                    // Of several jobs from one peer, only its newest is still wanted.
                    let mut newest: Vec<PlanJob> = Vec::new();
                    for job in std::iter::once(first).chain(job_queue.try_iter()) {
                        newest.retain(|old| old.peer != job.peer);
                        newest.push(job);
                    }
                    for job in newest {
                        let waited = job.asked.elapsed();
                        if map.size().0 > MAX_MAP_TILES {
                            map = NavMap::for_player();
                        }
                        let (plan, chunks) = make_plan(&shared, &mut map, &job);
                        // The first two lines: whether it reached the goal, and what it cost.
                        let summary = plan.lines().take(2).collect::<Vec<_>>().join(" | ");
                        info!(
                            "Plan for {} from {:?} to {:?}, after {waited:?} in the queue, \
                             {chunks} chunks: {summary}",
                            job.peer, job.start, job.goal
                        );
                        let done = PlanDone {
                            peer: job.peer,
                            id: job.id,
                            plan,
                        };
                        if done_queue.send(done).is_err() {
                            return;
                        }
                    }
                }
            })
            .expect("could not start the plan thread");
        Self { jobs, done }
    }

    pub(crate) fn ask(&self, job: PlanJob) {
        let _ = self.jobs.send(job);
    }

    /// The plans made since the last call.
    pub(crate) fn take_done(&self) -> Vec<PlanDone> {
        self.done.try_iter().collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::net::world::world_model::{
        chunk::{CompactPixel, Pixel as WorldPixel},
        encoding::PixelRunner,
    };
    use shared::nav::Leg;

    const AIR: u16 = 0;
    const ROCK: u16 = 1;
    const WATER: u16 = 2;

    fn materials() -> Materials {
        let mut materials = Materials::default();
        materials.insert(ROCK, (0, 0, CellType::Liquid(LiquidType::Static), 0));
        materials.insert(WATER, (0, 0, CellType::Liquid(LiquidType::Liquid), 0));
        materials
    }

    /// Chunk data for a world given as a material by world pixel.
    fn chunk_of(world: &impl Fn(i32, i32) -> u16, chunk: ChunkCoord) -> ChunkData {
        let mut runner = PixelRunner::<CompactPixel>::new();
        for y in 0..CHUNK {
            for x in 0..CHUNK {
                let material = world(chunk.0 * CHUNK + x, chunk.1 * CHUNK + y);
                runner.put_pixel(
                    WorldPixel {
                        flags: PixelFlags::Normal,
                        material,
                    }
                    .to_compact(),
                );
            }
        }
        ChunkData {
            runs: runner.build(),
        }
    }

    /// The shared cells of the chunks `xs` by `ys` of a world, made from stored chunk data.
    fn cells_of(
        world: impl Fn(i32, i32) -> u16,
        xs: std::ops::Range<i32>,
        ys: std::ops::Range<i32>,
    ) -> SharedCells {
        let materials = materials();
        let shared = SharedCells::default();
        let mut version = 0;
        for cy in ys {
            for cx in xs.clone() {
                let coord = ChunkCoord(cx, cy);
                let cells = stored_cells(&chunk_of(&world, coord), &materials);
                version += 1;
                shared.write().unwrap().insert(coord, (version, cells));
            }
        }
        shared
    }

    #[test]
    fn one_rock_pixel_makes_a_solid_cell() {
        let shared = cells_of(|x, y| if (x, y) == (6, 9) { ROCK } else { AIR }, 0..1, 0..1);
        let terrain = StoredTerrain::new(&shared);
        assert_eq!(terrain.cell(1, 2), Cell::Solid);
        assert_eq!(terrain.cell(0, 2), Cell::Open);
        assert_eq!(terrain.cell(1, 1), Cell::Open);
    }

    #[test]
    fn cells_follow_their_pixels() {
        let world = |x: i32, y: i32| {
            if y >= 64 {
                WATER
            } else if x < 0 {
                ROCK
            } else {
                AIR
            }
        };
        let shared = cells_of(world, -1..1, 0..1);
        let terrain = StoredTerrain::new(&shared);
        assert_eq!(terrain.cell(4, 20), Cell::Liquid);
        assert_eq!(terrain.cell(-1, 4), Cell::Solid);
        assert_eq!(terrain.cell(4, 4), Cell::Open);
        assert_eq!(terrain.cell(-30, 4), Cell::Solid);
    }

    #[test]
    fn a_chunk_the_host_does_not_have_is_unknown() {
        let shared = cells_of(|_, _| AIR, 0..1, 0..1);
        let terrain = StoredTerrain::new(&shared);
        assert_eq!(terrain.cell(3, 3), Cell::Open);
        assert_eq!(terrain.cell(CHUNK_CELLS, 3), Cell::Unknown);
        assert_eq!(terrain.cell(-1, 3), Cell::Unknown);
    }

    /// A rectangle across chunk borders, and into a chunk the host does not have, reads the same
    /// as its cells one by one.
    #[test]
    fn a_rectangle_reads_as_its_cells() {
        let world = |x: i32, y: i32| if (x / 4 + y / 4) % 3 == 0 { ROCK } else { AIR };
        let shared = cells_of(world, -1..1, -1..1);
        let terrain = StoredTerrain::new(&shared);
        // Chunks -1..1 hold cells -32..32; the rectangle goes 9 cells below them.
        let (cx, cy, width, height) = (-20, -9, 33, 50);
        let mut rect = vec![Cell::Open; width * height];
        terrain.read_rect(cx, cy, width, height, &mut rect);
        for row in 0..height {
            for column in 0..width {
                let (x, y) = (cx + column as i32, cy + row as i32);
                assert_eq!(rect[row * width + column], terrain.cell(x, y), "{x},{y}");
            }
        }
        assert!(rect.contains(&Cell::Unknown) && rect.contains(&Cell::Solid));
    }

    /// A live chunk and the same chunk stored give the same cells.
    #[test]
    fn live_and_stored_cells_agree() {
        let world = |x: i32, y: i32| match (x * 7 + y * 3) % 23 {
            0 => ROCK,
            1..4 => WATER,
            _ => AIR,
        };
        let materials = materials();
        let data = chunk_of(&world, ChunkCoord(0, 0));
        let mut chunk = Chunk::default();
        data.apply_to_chunk(&mut chunk);
        assert_eq!(
            live_cells(&chunk, &materials),
            stored_cells(&data, &materials)
        );
    }

    /// Marked chunks get their cells within the time limit; a removed chunk loses them, and a
    /// chunk made a moment ago waits.
    #[test]
    fn refresh_makes_marked_chunks() {
        let materials = materials();
        let data = chunk_of(&|_, y| if y > 64 { ROCK } else { AIR }, ChunkCoord(0, 0));
        let mut nav = NavCells::default();
        nav.mark([ChunkCoord(0, 0), ChunkCoord(1, 0)]);
        nav.refresh(&materials, |coord| {
            if coord == ChunkCoord(0, 0) {
                ChunkSource::Stored(&data)
            } else {
                ChunkSource::Missing
            }
        });
        let shared = nav.shared();
        assert!(shared.read().unwrap().contains_key(&ChunkCoord(0, 0)));
        assert!(!shared.read().unwrap().contains_key(&ChunkCoord(1, 0)));

        nav.mark([ChunkCoord(0, 0)]);
        nav.refresh(&materials, |_| ChunkSource::Missing);
        assert!(
            shared.read().unwrap().contains_key(&ChunkCoord(0, 0)),
            "made again too soon"
        );
        assert!(nav.pending.contains(&ChunkCoord(0, 0)));
    }

    /// A plan across many chunks: a floor 3000 px long with a gap the body can fly.
    #[test]
    fn plans_across_stored_chunks() {
        let world = |x: i32, y: i32| {
            let floor = (200..216).contains(&y) && !(1500..1560).contains(&x);
            if floor || !(-64..3200).contains(&x) || !(-400..400).contains(&y) {
                ROCK
            } else {
                AIR
            }
        };
        let shared = cells_of(world, -1..26, -4..4);
        let terrain = StoredTerrain::new(&shared);
        let mut map = NavMap::for_player();
        let mut planner = Planner::new(&terrain, &mut map);
        let plan = planner.plan((100.0, 195.0), (3000.0, 195.0), 3.0);
        assert!(plan.reached, "{plan:?}");
        assert!(plan.legs.iter().any(|leg| matches!(leg, Leg::Fly { .. })));
        assert!(terrain.chunks_read() > 20);
    }

    /// The plan thread answers each peer with its newest request.
    #[test]
    fn the_plan_thread_answers() {
        let shared = cells_of(|_, y| if y >= 100 { ROCK } else { AIR }, -1..6, -1..2);
        let thread = PlanThread::start(shared);
        thread.ask(PlanJob {
            peer: OmniPeerId(7),
            id: 3,
            start: (0.0, 96.0),
            goal: (500.0, 96.0),
            fuel: 3.0,
            asked: Instant::now(),
        });
        let started = Instant::now();
        let done = loop {
            if let Some(done) = thread.take_done().pop() {
                break done;
            }
            assert!(started.elapsed() < Duration::from_secs(5), "no answer");
            thread::yield_now();
        };
        assert_eq!((done.peer, done.id), (OmniPeerId(7), 3));
        assert!(done.plan.starts_with("plan 1 "), "{}", done.plan);
    }

    /// A number from the stats line of a plan's text.
    fn stat(plan: &str, key: &str) -> f64 {
        let line = plan.lines().nth(1).unwrap();
        let prefix = format!("{key}=");
        line.split(' ')
            .find_map(|word| word.strip_prefix(&prefix))
            .unwrap_or_else(|| panic!("no {key} in {line}"))
            .parse()
            .unwrap()
    }

    /// A stage-wide plan, timed: ledges 12 000 px across and 3 000 px down. Then the same plan
    /// with the map kept, and after the terrain changed.
    #[test]
    fn a_plan_across_a_stage() {
        let world = |x: i32, y: i32| {
            if !(-64..12_100).contains(&x) || !(-400..3_400).contains(&y) {
                return ROCK;
            }
            // A ledge 160 px wide every 200 px to the side, each 40 px lower than the last.
            let step = x.div_euclid(200);
            let top = 200 + step * 40;
            if x.rem_euclid(200) < 160 && (top..top + 12).contains(&y) {
                ROCK
            } else {
                AIR
            }
        };
        let shared = cells_of(world, -1..96, -4..28);
        let job = PlanJob {
            peer: OmniPeerId(1),
            id: 1,
            start: (60.0, 195.0),
            goal: (12_060.0, 195.0 + 60.0 * 40.0),
            fuel: 3.0,
            asked: Instant::now(),
        };
        let mut map = NavMap::for_player();
        let mut plan = |name: &str| {
            let started = Instant::now();
            let (plan, chunks) = make_plan(&shared, &mut map, &job);
            println!(
                "stage plan, {name}: {:?}, {chunks} chunks: {}",
                started.elapsed(),
                plan.lines().nth(1).unwrap()
            );
            plan
        };
        let first = plan("new map");
        assert!(first.starts_with("plan 1 "), "{first}");
        let again = plan("kept map");
        assert!(again.starts_with("plan 1 "), "{again}");
        // Most of what the plan needs is in the map: only a little is read or searched anew.
        assert!(
            stat(&again, "tiles") < stat(&first, "tiles") / 10.0,
            "{again}"
        );
        assert!(
            stat(&again, "plan_ms") < stat(&first, "plan_ms") / 3.0,
            "{again}"
        );

        // A wall of rock, a column of chunks from the top of the world to the bottom, cuts the
        // way; when it goes, the way is open again.
        let rock: Arc<[Cell]> = vec![Cell::Solid; CHUNK_CELL_COUNT].into();
        let wall: Vec<ChunkCoord> = (-4..28).map(|cy| ChunkCoord(47, cy)).collect();
        let before: Vec<VersionedCells> = wall
            .iter()
            .map(|coord| shared.read().unwrap()[coord].clone())
            .collect();
        for (i, coord) in wall.iter().enumerate() {
            let version = 1_000_000 + i as u64;
            shared
                .write()
                .unwrap()
                .insert(*coord, (version, rock.clone()));
        }
        let walled = plan("walled off");
        assert!(walled.starts_with("plan 0 "), "{walled}");
        assert!(stat(&walled, "tiles_rebuilt") > 0.0, "{walled}");
        for (i, (coord, (_, cells))) in wall.iter().zip(before).enumerate() {
            let version = 2_000_000 + i as u64;
            shared.write().unwrap().insert(*coord, (version, cells));
        }
        let opened = plan("opened again");
        assert!(opened.starts_with("plan 1 "), "{opened}");
    }
}
