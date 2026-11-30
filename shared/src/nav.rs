//! A path planner for a body that walks and has a small tank of flight, like the player.
//!
//! The planner works on the engine's pathfinding cells (`CELL` pixels each). A *node* is a place
//! where the body fits. A *floor* node is one where it can stand: flight refills there. Floor nodes
//! that connect by walking form a *platform*, and a floor node with no floor to walk to on one side
//! is an *edge* of it.
//!
//! A search never steps along a floor: the body can walk the length of a platform, so the nodes
//! of the search are only the edges of platforms, and the air while flying or dropping. A flight
//! is an A* through the air from one edge, with fuel as its cost and one tank as its limit,
//! leaning toward the goal. It stops at each platform it lands on, and goes on from there when the
//! plan needs another landing. With nothing in the way it goes straight; around rock it bends.
//! Terrain is read only where a search goes, and each floor once, to find where it ends.
//!
//! Two searches run by turns, from the start and backward from the goal, and the plan is found
//! where they meet. Each is greedy: it goes on from the node with the least distance to its aim
//! plus cost of the move there, not the cost from where it began. A goal that is shut in ends the
//! backward search after a few platforms.
//!
//! The numbers of `FlightModel::player` come from a simulation of the engine's own formulas; see
//! `player_flight.md` in the engine notes.

use std::cmp::Reverse;
use std::collections::{BinaryHeap, VecDeque};
use std::fmt::Write;
use std::time::{Duration, Instant};

use rustc_hash::{FxHashMap, FxHashSet};

/// Side of a terrain cell in pixels.
pub const CELL: i32 = 4;

/// What fills a terrain cell.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Cell {
    Open,
    /// At least one solid pixel.
    Solid,
    Liquid,
    /// A material that hurts: fire, poison, radioactive.
    Harmful,
    /// No data: the chunk is not loaded.
    Unknown,
}

pub trait Terrain {
    /// The cell at cell coordinates (pixels / `CELL`, rounded down).
    fn cell(&self, cx: i32, cy: i32) -> Cell;

    /// The cells of the rectangle `width` x `height` from `(cx, cy)`, row by row, into `out`. A
    /// terrain whose cells lie in rows can copy them faster than `cell` one by one.
    fn read_rect(&self, cx: i32, cy: i32, width: usize, height: usize, out: &mut [Cell]) {
        for row in 0..height {
            for column in 0..width {
                out[row * width + column] = self.cell(cx + column as i32, cy + row as i32);
            }
        }
    }

    /// A number that changes when any cell of the rectangle changes, if the terrain keeps one. A
    /// `NavMap` checks its tiles with it; without it, it compares the cells.
    fn stamp(&self, _cx: i32, _cy: i32, _width: usize, _height: usize) -> Option<u64> {
        None
    }
}

/// A place for the body, in cell units. The body is 5 px wide and 8 px tall, so it covers the cells
/// `x - 1 ..= x` by `y - 1 ..= y`, and its position in pixels is `node_to_px`.
pub type Node = (i32, i32);

pub fn node_to_px((x, y): Node) -> (i32, i32) {
    (x * CELL, y * CELL + 2)
}

pub fn px_to_node(x: f32, y: f32) -> Node {
    (
        (x / CELL as f32).round() as i32,
        ((y - 1.5) / CELL as f32).round() as i32,
    )
}

/// The player's tank of flight in seconds, `fly_time_max` in player.xml. Plans assume it: a tank
/// changed by a perk is not planned for.
pub const PLAYER_TANK: f32 = 3.0;

/// How the body flies and walks. Fuel is seconds of flight; times are seconds.
#[derive(Clone, Copy, Debug)]
pub struct FlightModel {
    /// Fuel a flight may use without risk: the tank less a margin; see `full_tank`.
    pub tank: f32,
    /// Fuel to climb one cell at a constant burn.
    pub climb_fuel: f32,
    /// Fuel to cross one cell in level flight, pulsing.
    pub level_fuel: f32,
    /// Fuel the tank gains each second on the ground.
    pub recharge: f32,
    pub climb_time: f32,
    pub level_time: f32,
    pub fall_time: f32,
    pub walk_time: f32,
}

/// The extra cost, in seconds, of a flight that needs more fuel than the planner's margin allows.
const RISK_COST: f32 = 30.0;

impl FlightModel {
    /// Part of the tank a plan may use. The rest covers the difference between this model and the
    /// real flight.
    pub const MARGIN: f32 = 0.8;

    /// The whole tank. A plan may use all of it, but a flight that needs more than `tank` costs
    /// `risk` more, so a plan takes it only when it has no other way.
    pub fn full_tank(&self) -> f32 {
        self.tank / Self::MARGIN
    }

    /// The extra cost, in seconds, of a flight that needs more than `tank`.
    pub fn risk(&self, fuel: f32) -> f32 {
        if fuel > self.tank { RISK_COST } else { 0.0 }
    }

    /// The player's body with a tank of `fly_time_max` seconds.
    pub fn player(fly_time_max: f32) -> Self {
        let cell = CELL as f32;
        Self {
            tank: fly_time_max * Self::MARGIN,
            // A constant burn from the ground climbs 217 px in 3 s.
            climb_fuel: 3.0 / 217.0 * cell,
            // Pulsing 9 frames on, 23 off holds the height for 590 px on 3 s of fuel.
            level_fuel: 3.0 / 590.0 * cell,
            recharge: 6.0,
            climb_time: cell / 71.67,
            level_time: cell / 56.0,
            fall_time: cell / 130.0,
            walk_time: cell / 57.0,
        }
    }
}

/// One part of a plan. Points are pixels, in order, and start where the part before ended.
#[derive(Clone, PartialEq, Debug)]
pub enum Leg {
    Walk {
        points: Vec<(i32, i32)>,
    },
    /// A flight from the ground to the next landing that needs `fuel` in the tank at take-off.
    Fly {
        points: Vec<(i32, i32)>,
        fuel: f32,
    },
}

#[derive(Clone, Debug, Default)]
pub struct Plan {
    pub legs: Vec<Leg>,
    /// Whether the plan ends at the goal. If not, it ends at the place found nearest to it.
    pub reached: bool,
    /// Platforms the search went on from.
    pub expanded: usize,
    /// Flight searches run, and the nodes they looked at in all.
    pub flight_searches: usize,
    pub flight_nodes: usize,
    /// What the plan cost, for the debug readout.
    pub stats: Stats,
}

/// What a plan cost. The times do not overlap: the time of a flight search leaves out the tiles
/// and platforms it made, and the time of a platform leaves out its tiles.
#[derive(Clone, Copy, Debug, Default)]
pub struct Stats {
    /// Tiles of terrain read new, and the time to read them and to check known ones.
    pub tiles: usize,
    pub tile_time: Duration,
    /// Known tiles checked for changes, those built again, and the time of the checks (a part of
    /// `tile_time`).
    pub tiles_checked: usize,
    pub tiles_rebuilt: usize,
    pub check_time: Duration,
    /// Landings taken from flight caches without a search.
    pub cached_landings: usize,
    /// What the map holds after the plan: tiles, platforms alive, and flight caches.
    pub map_tiles: usize,
    pub map_platforms: usize,
    pub map_flights: usize,
    /// Platforms walked, their floor nodes, and the time to walk them.
    pub platforms: usize,
    pub platform_nodes: usize,
    pub platform_time: Duration,
    /// The time of the flight searches.
    pub flight_time: Duration,
    /// The time of the whole plan.
    pub total_time: Duration,
    /// Flight searches made (one for each platform expanded), landings they found, searches that
    /// ran out of landings, and the squares those had reached.
    pub searches_made: usize,
    pub landings: usize,
    pub searches_done: usize,
    pub done_nodes: usize,
    /// Take-off nodes of the platforms expanded.
    pub take_off_nodes: usize,
}

impl Stats {
    /// Terrain cells read: a tile reads one more row and column than its nodes, and one more row.
    pub fn cells(&self) -> usize {
        self.tiles * (TILE as usize + 1) * (TILE as usize + 2)
    }

    /// The time not in tiles, platforms or flight searches: the search over platforms, and the
    /// way to the legs.
    pub fn other_time(&self) -> Duration {
        self.total_time
            .saturating_sub(self.tile_time)
            .saturating_sub(self.platform_time)
            .saturating_sub(self.flight_time)
    }
}

/// A link for the debug overlay: take-off and landing in pixels, and the fuel it needs.
pub type DebugLink = ((i32, i32), (i32, i32), f32);

/// A way from one platform to another: a flight, or a step where one long floor was cut in two.
#[derive(Clone, Debug)]
pub struct Link {
    /// Every node of the way, from the take-off node to the landing node.
    pub route: Vec<Node>,
    pub to_platform: u32,
    pub fuel: f32,
    pub time: f32,
    /// A step on foot, not a flight.
    pub walk: bool,
}

impl Link {
    pub fn from(&self) -> Node {
        self.route[0]
    }

    pub fn to(&self) -> Node {
        *self.route.last().unwrap()
    }
}

#[derive(Default)]
struct Platform {
    nodes: Vec<Node>,
    /// Floor nodes with no floor to walk to on one side, and that side (-1 left, 1 right).
    edges: Vec<(Node, i32)>,
    /// Steps on foot to a floor node of another platform; see `PLATFORM_CAP`.
    seams: Vec<(Node, Node)>,
    /// The box around its nodes: min x, min y, max x, max y.
    bounds: (i32, i32, i32, i32),
    /// False once a tile it was walked over changed; its id is not used again.
    alive: bool,
    /// The tiles read to walk it.
    tiles: Vec<u32>,
    /// The flight caches that landed on it: (platform, backward, generation). They go when it
    /// goes.
    landed_by: Vec<(u32, bool, u32)>,
    /// The plan in which its tiles were last checked; see `NavMap::epoch`.
    checked: u64,
}

/// What read a tile, and so must go when the tile changes.
#[derive(Clone, Copy, Debug)]
enum Reader {
    Platform(u32),
    /// The flight cache of (platform, backward), of this generation.
    Flights(u32, bool, u32),
}

/// The flights of one platform in one direction, kept from plan to plan: the landings found so
/// far, in order of fuel, and the search, paused where it stopped. A search finds the same
/// landings in the same order whatever a plan skips, so any later plan can use them.
struct FlightCache {
    generation: u32,
    take_offs: usize,
    landings: Vec<Link>,
    /// The platforms of `landings`: a later landing on one of them is not a new one.
    landed: FxHashSet<u32>,
    /// None once it has found every landing, or while it runs.
    search: Option<FlightSearch>,
    done: bool,
    /// The tiles the take-off nodes and the search read.
    tiles: FxHashSet<u32>,
    /// The plan in which its tiles were last checked.
    checked: u64,
}

/// What the planner learned of a world, kept from plan to plan: its tiles, its platforms, and
/// the flights between them. Each plan checks a tile once before it uses it, and builds it again
/// if its terrain changed; the platforms and flights that read it go with it. So the world is
/// mapped over time, and a plan through known parts does little new work.
///
/// Take-off points and flights depend on the tank, so a map is for one `FlightModel`.
pub struct NavMap {
    model: FlightModel,
    tiles: Vec<Tile>,
    tile_index: FxHashMap<(i32, i32), u32>,
    platforms: Vec<Platform>,
    flights: FxHashMap<(u32, bool), FlightCache>,
    /// Counts the plans; a tile, platform or flight cache checked in this plan is known good.
    epoch: u64,
    next_generation: u32,
}

impl NavMap {
    pub fn new(model: FlightModel) -> Self {
        Self {
            model,
            tiles: Vec::new(),
            tile_index: FxHashMap::default(),
            platforms: Vec::new(),
            flights: FxHashMap::default(),
            epoch: 0,
            next_generation: 0,
        }
    }

    pub fn model(&self) -> FlightModel {
        self.model
    }

    /// A map for the player's body with the default tank, `PLAYER_TANK`.
    pub fn for_player() -> Self {
        Self::new(FlightModel::player(PLAYER_TANK))
    }

    /// Tiles and platforms known, the platforms alive, and the flight caches.
    pub fn size(&self) -> (usize, usize, usize) {
        let alive = self.platforms.iter().filter(|p| p.alive).count();
        (self.tiles.len(), alive, self.flights.len())
    }
}

/// A tile's readers are pruned of those that went when there are more than this.
const READER_PRUNE: usize = 64;

/// The most floor nodes in one platform. A longer floor is cut into several platforms, which link
/// with steps on foot.
const PLATFORM_CAP: usize = 4096;

/// How far below a platform a flight may land, in cells. It is free to fall, so this is not a
/// limit of the tank.
const MAX_FALL: i32 = 256;

/// The flights from the take-off nodes of one platform, all together, or from the body in the air:
/// a search through the squares of
/// the air quadtree, in order of fuel, that stops at each landing and goes on from there when asked
/// for the next. So the landings come in order of the fuel they need.
///
/// A search from the goal's side runs backward: it finds the flights that end at its platform, so
/// a step up costs what the same step down costs a flight, and the other way round.
#[derive(Default)]
struct FlightSearch {
    own: Option<u32>,
    backward: bool,
    budget: f32,
    /// The take-off nodes, until the search starts from all of them.
    waiting: Vec<Node>,
    /// fuel, time, and the square before, for every square of the air quadtree reached.
    reached: SquareMap,
    queue: BinaryHeap<Reverse<(u32, u32, u32)>>,
    /// The landing the last call stopped at, not yet expanded.
    pending: Option<u32>,
}

/// What a flight search knows of each square it reached: (fuel, time, the square before). One
/// array for each tile it reached, with an entry for each square of the tile, so a look-up is an
/// index, not a hash of the square.
#[derive(Default)]
struct SquareMap {
    tiles: FxHashMap<u32, Box<[Reached]>>,
    /// The tile looked up last, and where its array is.
    last: Option<(u32, *mut Reached)>,
    /// Squares reached.
    len: usize,
}

/// An entry of a `SquareMap` that is not set.
const UNSET: Reached = (u32::MAX, 0.0, 0);

impl SquareMap {
    fn get(&mut self, key: u32) -> Option<Reached> {
        let tile = key >> LEAF_BITS;
        let leaf = (key & LEAF_MASK) as usize;
        let entry = match self.last {
            Some((last, array)) if last == tile => {
                // SAFETY: the array is a boxed slice of this map that is never freed or moved
                // while the map lives, and `leaf` is a square of that tile.
                unsafe { *array.add(leaf) }
            }
            _ => {
                let array = self.tiles.get_mut(&tile)?;
                self.last = Some((tile, array.as_mut_ptr()));
                array[leaf]
            }
        };
        (entry.0 != u32::MAX).then_some(entry)
    }

    /// Set the entry of a square, in a tile of `count` squares.
    fn set(&mut self, key: u32, count: usize, entry: Reached) {
        let tile = key >> LEAF_BITS;
        let leaf = (key & LEAF_MASK) as usize;
        let array = self
            .tiles
            .entry(tile)
            .or_insert_with(|| vec![UNSET; count].into_boxed_slice());
        if array[leaf].0 == u32::MAX {
            self.len += 1;
        }
        array[leaf] = entry;
        self.last = Some((tile, array.as_mut_ptr()));
    }
}

/// What a call of a flight search found.
enum Flight {
    Landed(Link),
    /// It used its slice of work without a landing; the next call goes on.
    Paused,
    /// There are no more landings.
    Done,
}

/// The most nodes one call of a flight search looks at, so the two searches of a plan share the
/// work in small parts.
const SLICE: usize = 256;

/// A fixed cost of each flight, in seconds: taking off, landing, and the risk of a missed landing.
/// Level flight is about as fast as walking, so without it a chain of short hops costs no more than
/// the walk it replaces, and a plan hops where a player would walk.
const FLIGHT_COST: f32 = 2.0;

/// The search over platforms is a weighted A*: the time so far plus this many times the distance
/// to the aim, in seconds of walking. More than 1 makes it lean toward the aim and not spread out
/// around where it began; the time so far keeps a chain of many cheap hops from beating one long
/// walk.
const GREED: f32 = 3.0;

/// How much later, in seconds of the search's order, a platform flies once more for each flight it
/// already found. The search goes on from the newest landing first.
const RETRY_PENALTY: f32 = 0.5;

/// How far from the asked point the start and the goal may be moved to a free node, in cells.
const SNAP: i32 = 16;

/// The steps of a walk: one cell to the side, and at most two up or down. The body walks over a
/// step of one cell (4 px) and clears two with a jump, which rises 12 px and uses no flight.
const WALK_RISES: [i32; 5] = [0, -1, 1, -2, 2];

/// The steps of a flight: (dx, dy).
const STEPS: [(i32, i32); 8] = [
    (0, -1),
    (1, 0),
    (-1, 0),
    (0, 1),
    (1, -1),
    (-1, -1),
    (1, 1),
    (-1, 1),
];

/// Fuel in a flight search is counted in these units, so it can be ordered exactly.
const FUEL_UNITS: f32 = 100_000.0;

/// Side of a tile in nodes: 128 px, about a quarter of what one tank flies level. It is also the
/// largest square of the air quadtree.
const TILE: i32 = 32;
const TILE_AREA: usize = (TILE * TILE) as usize;

// What a node is like, in `Tile::kinds`.
const FREE: u8 = 1;
const WET: u8 = 2;
const BLOCKED: u8 = 3;
const KIND: u8 = 0x0f;
/// The body can stand here.
const FLOOR: u8 = 0x10;
/// A floor where a flight can take off: under the edge of a platform above.
const TAKE_OFF: u8 = 0x20;

const NO_PLATFORM: u32 = u32::MAX;

/// A square of the air quadtree is named by its tile's index and its own in the tile: the tile in
/// the high bits, LEAF_BITS for the square. A tile has at most TILE_AREA squares.
const LEAF_BITS: u32 = 10;
const LEAF_MASK: u32 = (1 << LEAF_BITS) - 1;
const NO_LEAF: u16 = u16::MAX;

/// A square of the air quadtree in its tile: x, y and side, in nodes, and what it is
/// (`SQUARE_FLOOR`, `SQUARE_WET`).
type Square = (u8, u8, u8, u8);

/// A square of one floor node.
const SQUARE_FLOOR: u8 = 1;
/// A square of liquid.
const SQUARE_WET: u8 = 2;

/// The entry of a flight search for a square: fuel, time, and the square before.
type Reached = (u32, f32, u32);

/// What the planner knows about the nodes of a square of `TILE` by `TILE` nodes.
struct Tile {
    /// Its first node, in world nodes.
    origin: (i32, i32),
    kinds: Box<[u8]>,
    /// The air quadtree: the square of each node (`NO_LEAF` where blocked), and each square as
    /// (x, y, side) in the tile. See `build_squares`.
    leaf_of: Box<[u16]>,
    squares: Vec<Square>,
    /// The neighbours of each square, found the first time they are needed; see `neighbours`.
    beside: Vec<Option<Box<[u32]>>>,
    platforms: Box<[u32]>,
    /// The floor nodes of the tile, by their place in it.
    floors: Vec<u16>,
    /// To find out whether its terrain changed: the terrain's stamp of the cells it read, or, for
    /// a terrain without stamps, the cells.
    stamp: Option<u64>,
    cells: Option<Box<[Cell]>>,
    /// The plan in which it was checked, and in which it and its neighbours were; a square's
    /// neighbours can be in the tiles around it.
    checked: u64,
    ready: u64,
    readers: Vec<Reader>,
}

pub struct Planner<'a, T: Terrain> {
    terrain: &'a T,
    model: FlightModel,
    map: &'a mut NavMap,
    /// The tile looked up last.
    last_tile: Option<((i32, i32), u32)>,
    /// While set, the tiles looked up go in it; see `begin_reading`.
    reading: Option<FxHashSet<u32>>,
    flight_searches: usize,
    flight_nodes: usize,
    stats: Stats,
    /// For the debug overlay, set by `record_squares`: the squares the flight searches expanded,
    /// and the squares of the flights in the plan.
    record: bool,
    searched: Vec<u32>,
    path_squares: Vec<u32>,
}

impl<'a, T: Terrain> Planner<'a, T> {
    /// A planner over `terrain` that keeps what it learns in `map`. Make one for each plan: the
    /// map takes each new planner as a new plan, in which every tile is checked again.
    pub fn new(terrain: &'a T, map: &'a mut NavMap) -> Self {
        map.epoch += 1;
        Self {
            terrain,
            model: map.model,
            map,
            last_tile: None,
            reading: None,
            flight_searches: 0,
            flight_nodes: 0,
            stats: Stats::default(),
            record: false,
            searched: Vec::new(),
            path_squares: Vec::new(),
        }
    }

    /// Keep the squares of the air quadtree that the plan goes through, for `debug_text`.
    pub fn record_squares(&mut self) {
        self.record = true;
    }

    /// From now on, note the tiles looked up, until `end_reading`. Returns what was noted
    /// before, to give back to `end_reading`; readings nest.
    fn begin_reading(&mut self) -> Option<FxHashSet<u32>> {
        // The tile looked up last must be looked up again to be noted.
        self.last_tile = None;
        self.reading.replace(FxHashSet::default())
    }

    /// The tiles looked up since `begin_reading`. They are also noted in the reading around it.
    fn end_reading(&mut self, outer: Option<FxHashSet<u32>>) -> FxHashSet<u32> {
        let read = std::mem::replace(&mut self.reading, outer).unwrap_or_default();
        if let Some(outer) = &mut self.reading {
            outer.extend(read.iter().copied());
        }
        self.last_tile = None;
        read
    }

    /// The cells a tile is made from: one more column on the left, one more row on top and one
    /// below, as a node covers the cells x - 1 ..= x by y - 1 ..= y and stands on the row y + 1.
    const TILE_WIDTH: usize = TILE as usize + 1;
    const TILE_HEIGHT: usize = TILE as usize + 2;

    fn tile_cells_origin((tile_x, tile_y): (i32, i32)) -> (i32, i32) {
        (tile_x * TILE - 1, tile_y * TILE - 1)
    }

    fn build_tile(&self, key: (i32, i32)) -> Tile {
        const WIDTH: usize = TILE as usize + 1;
        const HEIGHT: usize = TILE as usize + 2;
        let (tile_x, tile_y) = key;
        let (x0, y0) = Self::tile_cells_origin(key);
        let mut cells = [Cell::Unknown; WIDTH * HEIGHT];
        self.terrain.read_rect(x0, y0, WIDTH, HEIGHT, &mut cells);
        let stamp = self.terrain.stamp(x0, y0, WIDTH, HEIGHT);

        let mut kinds = vec![BLOCKED; TILE_AREA].into_boxed_slice();
        let mut floors = Vec::new();
        for j in 0..TILE as usize {
            for i in 0..TILE as usize {
                let mut kind = FREE;
                for cell in [
                    cells[j * WIDTH + i],
                    cells[j * WIDTH + i + 1],
                    cells[(j + 1) * WIDTH + i],
                    cells[(j + 1) * WIDTH + i + 1],
                ] {
                    match cell {
                        Cell::Open => {}
                        Cell::Liquid => kind = kind.max(WET),
                        Cell::Solid | Cell::Harmful | Cell::Unknown => kind = BLOCKED,
                    }
                }
                // The body can stand where it fits, it is dry, and there is ground under it.
                let ground = cells[(j + 2) * WIDTH + i] == Cell::Solid
                    || cells[(j + 2) * WIDTH + i + 1] == Cell::Solid;
                let index = j * TILE as usize + i;
                if kind == FREE && ground {
                    kind |= FLOOR;
                    floors.push(index as u16);
                }
                kinds[index] = kind;
            }
        }
        let (leaf_of, squares) = build_squares(&kinds);
        Tile {
            origin: (tile_x * TILE, tile_y * TILE),
            kinds,
            leaf_of,
            beside: vec![None; squares.len()],
            squares,
            platforms: vec![NO_PLATFORM; TILE_AREA].into_boxed_slice(),
            floors,
            cells: stamp.is_none().then(|| cells.to_vec().into_boxed_slice()),
            stamp,
            checked: self.map.epoch,
            ready: 0,
            readers: Vec::new(),
        }
    }

    fn tile_at(&mut self, key: (i32, i32)) -> usize {
        if let Some((last, index)) = self.last_tile
            && last == key
        {
            return index as usize;
        }
        let index = match self.map.tile_index.get(&key) {
            Some(&index) => index,
            None => {
                let started = Instant::now();
                let tile = self.build_tile(key);
                self.stats.tiles += 1;
                self.stats.tile_time += started.elapsed();
                self.map.tiles.push(tile);
                let index = self.map.tiles.len() as u32 - 1;
                self.map.tile_index.insert(key, index);
                index
            }
        };
        if self.map.tiles[index as usize].ready != self.map.epoch {
            self.make_ready(index as usize);
        }
        if let Some(reading) = &mut self.reading {
            reading.insert(index);
        }
        self.last_tile = Some((key, index));
        index as usize
    }

    /// The keys of the tiles around a tile.
    fn around(key: (i32, i32)) -> impl Iterator<Item = (i32, i32)> {
        (-1..=1)
            .flat_map(move |dy| (-1..=1).map(move |dx| (key.0 + dx, key.1 + dy)))
            .filter(move |&other| other != key)
    }

    fn tile_key(&self, index: usize) -> (i32, i32) {
        let (x, y) = self.map.tiles[index].origin;
        (x / TILE, y / TILE)
    }

    /// Check a tile and the tiles around it, which its squares' neighbours can be in.
    fn make_ready(&mut self, index: usize) {
        self.check_tile(index);
        let key = self.tile_key(index);
        for other in Self::around(key) {
            if let Some(&other) = self.map.tile_index.get(&other) {
                self.check_tile(other as usize);
            }
        }
        self.map.tiles[index].ready = self.map.epoch;
    }

    /// Check once in each plan whether the terrain of a tile changed, and if it did, build it
    /// again.
    fn check_tile(&mut self, index: usize) {
        let epoch = self.map.epoch;
        if self.map.tiles[index].checked == epoch {
            return;
        }
        let started = Instant::now();
        let key = self.tile_key(index);
        let (x0, y0) = Self::tile_cells_origin(key);
        let (width, height) = (Self::TILE_WIDTH, Self::TILE_HEIGHT);
        let tile = &self.map.tiles[index];
        let changed = match self.terrain.stamp(x0, y0, width, height) {
            Some(stamp) => tile.stamp != Some(stamp),
            None => {
                let mut cells = [Cell::Unknown; (TILE as usize + 1) * (TILE as usize + 2)];
                self.terrain.read_rect(x0, y0, width, height, &mut cells);
                tile.cells.as_deref() != Some(&cells[..])
            }
        };
        self.stats.tiles_checked += 1;
        self.stats.check_time += started.elapsed();
        self.stats.tile_time += started.elapsed();
        if changed {
            self.rebuild_tile(index);
        } else {
            self.map.tiles[index].checked = epoch;
        }
    }

    /// Build a tile again in its place, and drop what read the old one.
    fn rebuild_tile(&mut self, index: usize) {
        let started = Instant::now();
        let key = self.tile_key(index);
        let tile = self.build_tile(key);
        let old = std::mem::replace(&mut self.map.tiles[index], tile);
        self.stats.tiles_rebuilt += 1;
        self.stats.tile_time += started.elapsed();
        // The squares changed, so the neighbours that the tiles around found in it are wrong.
        for other in Self::around(key) {
            if let Some(&other) = self.map.tile_index.get(&other) {
                self.map.tiles[other as usize]
                    .beside
                    .iter_mut()
                    .for_each(|beside| *beside = None);
            }
        }
        for reader in old.readers {
            match reader {
                Reader::Platform(id) => self.kill_platform(id),
                Reader::Flights(platform, backward, generation) => {
                    self.drop_flights(platform, backward, Some(generation))
                }
            }
        }
    }

    /// A platform whose terrain changed: it goes, with the flights from it and onto it.
    fn kill_platform(&mut self, id: u32) {
        let platform = &mut self.map.platforms[id as usize];
        if !platform.alive {
            return;
        }
        platform.alive = false;
        let nodes = std::mem::take(&mut platform.nodes);
        let landed_by = std::mem::take(&mut platform.landed_by);
        platform.edges = Vec::new();
        platform.seams = Vec::new();
        platform.tiles = Vec::new();
        for (x, y) in nodes {
            if let Some(&tile) = self
                .map
                .tile_index
                .get(&(x.div_euclid(TILE), y.div_euclid(TILE)))
            {
                let i = (y.rem_euclid(TILE) * TILE + x.rem_euclid(TILE)) as usize;
                let platforms = &mut self.map.tiles[tile as usize].platforms;
                if platforms[i] == id {
                    platforms[i] = NO_PLATFORM;
                }
            }
        }
        for (platform, backward, generation) in landed_by {
            self.drop_flights(platform, backward, Some(generation));
        }
        self.drop_flights(id, false, None);
        self.drop_flights(id, true, None);
    }

    /// Drop the flight cache of a platform in one direction, if it is of `generation`.
    fn drop_flights(&mut self, platform: u32, backward: bool, generation: Option<u32>) {
        if let Some(cache) = self.map.flights.get(&(platform, backward))
            && generation.is_none_or(|generation| generation == cache.generation)
        {
            self.map.flights.remove(&(platform, backward));
        }
    }

    /// Whether a reader is still there.
    fn reader_alive(map: &NavMap, reader: Reader) -> bool {
        match reader {
            Reader::Platform(id) => map.platforms[id as usize].alive,
            Reader::Flights(platform, backward, generation) => map
                .flights
                .get(&(platform, backward))
                .is_some_and(|cache| cache.generation == generation),
        }
    }

    fn add_reader(&mut self, tile: u32, reader: Reader) {
        let map = &mut *self.map;
        let readers = &mut map.tiles[tile as usize].readers;
        readers.push(reader);
        if readers.len() > READER_PRUNE {
            let mut readers = std::mem::take(&mut map.tiles[tile as usize].readers);
            readers.retain(|&reader| Self::reader_alive(map, reader));
            map.tiles[tile as usize].readers = readers;
        }
    }

    /// The tile of a node, and the node's place in it.
    fn locate(&mut self, (x, y): Node) -> (usize, usize) {
        let tile = self.tile_at((x.div_euclid(TILE), y.div_euclid(TILE)));
        (
            tile,
            (y.rem_euclid(TILE) * TILE + x.rem_euclid(TILE)) as usize,
        )
    }

    fn kind(&mut self, node: Node) -> u8 {
        let (tile, i) = self.locate(node);
        self.map.tiles[tile].kinds[i]
    }

    fn passable(&mut self, node: Node) -> bool {
        self.kind(node) & KIND != BLOCKED
    }

    fn is_floor(&mut self, node: Node) -> bool {
        self.kind(node) & FLOOR != 0
    }

    fn platform_at(&mut self, node: Node) -> u32 {
        let (tile, i) = self.locate(node);
        self.map.tiles[tile].platforms[i]
    }

    /// The floor node at `node` or straight below it, if the way down is free and no longer than
    /// `MAX_FALL`.
    fn fall_from(&mut self, node: Node) -> Option<Node> {
        for drop in 0..=MAX_FALL {
            let below = (node.0, node.1 + drop);
            let kind = self.kind(below);
            if kind & FLOOR != 0 {
                return Some(below);
            }
            if kind & KIND == BLOCKED {
                return None;
            }
        }
        None
    }

    /// Whether the body can walk from one floor node to a floor node beside it. For a step of two
    /// cells it must fit in the corner it passes through: above the lower node.
    fn can_step(&mut self, from: Node, to: Node) -> bool {
        if (to.1 - from.1).abs() < 2 {
            return true;
        }
        let corner = if to.1 < from.1 {
            (from.0, to.1)
        } else {
            (to.0, from.1)
        };
        self.passable(corner)
    }

    /// The platform of a floor node. The first call for a platform walks all of it. A platform
    /// known from an earlier plan is checked first: if a tile it was walked over changed, it is
    /// walked again.
    fn platform_id(&mut self, node: Node) -> u32 {
        let known = self.platform_at(node);
        if known != NO_PLATFORM {
            let epoch = self.map.epoch;
            if self.map.platforms[known as usize].checked == epoch {
                return known;
            }
            for tile in self.map.platforms[known as usize].tiles.clone() {
                self.check_tile(tile as usize);
            }
            if self.map.platforms[known as usize].alive {
                self.map.platforms[known as usize].checked = epoch;
                return known;
            }
            // It went: its nodes are free again, and it is walked anew below.
            if self.platform_at(node) != NO_PLATFORM {
                return self.platform_at(node);
            }
        }
        let started = Instant::now();
        let tiles_before = self.stats.tile_time;
        let outer = self.begin_reading();
        let id = self.map.platforms.len() as u32;
        let mut platform = Platform {
            nodes: vec![node],
            bounds: (node.0, node.1, node.0, node.1),
            alive: true,
            checked: self.map.epoch,
            ..Platform::default()
        };
        let (tile, i) = self.locate(node);
        self.map.tiles[tile].platforms[i] = id;

        let mut next = 0;
        while next < platform.nodes.len() {
            let from = platform.nodes[next];
            next += 1;
            let bounds = &mut platform.bounds;
            *bounds = (
                bounds.0.min(from.0),
                bounds.1.min(from.1),
                bounds.2.max(from.0),
                bounds.3.max(from.1),
            );
            for side in [-1, 1] {
                let mut walks_on = false;
                for rise in WALK_RISES {
                    let to = (from.0 + side, from.1 + rise);
                    if !self.is_floor(to) || !self.can_step(from, to) {
                        continue;
                    }
                    walks_on = true;
                    let (tile, i) = self.locate(to);
                    let owner = self.map.tiles[tile].platforms[i];
                    if owner == NO_PLATFORM && platform.nodes.len() < PLATFORM_CAP {
                        self.map.tiles[tile].platforms[i] = id;
                        platform.nodes.push(to);
                    } else if owner != id {
                        // The floor goes on, but this platform is full.
                        platform.seams.push((from, to));
                    }
                }
                if !walks_on {
                    platform.edges.push((from, side));
                }
            }
        }
        let edges = platform.edges.clone();
        self.map.platforms.push(platform);
        self.mark_drops(&edges);
        let read = self.end_reading(outer);
        for &tile in &read {
            self.add_reader(tile, Reader::Platform(id));
        }
        self.map.platforms[id as usize].tiles = read.into_iter().collect();
        self.stats.platforms += 1;
        self.stats.platform_nodes += self.map.platforms[id as usize].nodes.len();
        let tiles = self.stats.tile_time - tiles_before;
        self.stats.platform_time += started.elapsed().saturating_sub(tiles);
        id
    }

    /// Drop straight down beside each edge. Where the drop lands, within one tank's climb, is a
    /// take-off point on the platform below: a flight straight up from it reaches this edge. The
    /// cell is only marked; the platform below is not walked now.
    fn mark_drops(&mut self, edges: &[(Node, i32)]) {
        let drop_reach = self.drop_reach();
        for &((x, y), side) in edges {
            let column = x + side;
            for drop in 0..=drop_reach {
                let below = (column, y + drop);
                let (tile, i) = self.locate(below);
                let kind = self.map.tiles[tile].kinds[i];
                if kind & KIND == BLOCKED {
                    break;
                }
                if kind & FLOOR != 0 {
                    self.map.tiles[tile].kinds[i] |= TAKE_OFF;
                    break;
                }
            }
        }
    }

    /// The deepest drop that makes a take-off point: the height one full tank climbs, in cells.
    fn drop_reach(&self) -> i32 {
        (self.model.full_tank() / self.model.climb_fuel) as i32 + 1
    }

    /// The nodes of a platform that flights start from: its edges, and the take-off points on it.
    /// A take-off point comes from the edge of a platform above, no higher than `drop_reach`, so
    /// first every platform in that strip above is walked, and its drops marked again: a tile
    /// built again has lost the marks of the platforms around it.
    fn take_offs(&mut self, id: u32) -> Vec<Node> {
        let (min_x, min_y, max_x, max_y) = self.map.platforms[id as usize].bounds;
        let (top, left, right) = (min_y - self.drop_reach(), min_x - 1, max_x + 1);
        let mut above = FxHashSet::default();
        for tile_y in top.div_euclid(TILE)..=max_y.div_euclid(TILE) {
            for tile_x in left.div_euclid(TILE)..=right.div_euclid(TILE) {
                let tile = self.tile_at((tile_x, tile_y));
                for k in 0..self.map.tiles[tile].floors.len() {
                    let i = self.map.tiles[tile].floors[k] as i32;
                    let node = (tile_x * TILE + i % TILE, tile_y * TILE + i / TILE);
                    let inside = (left..=right).contains(&node.0) && (top..max_y).contains(&node.1);
                    if inside {
                        above.insert(self.platform_id(node));
                    }
                }
            }
        }
        for other in above {
            if other != id {
                let edges = self.map.platforms[other as usize].edges.clone();
                self.mark_drops(&edges);
            }
        }
        let mut nodes: Vec<Node> = self.map.platforms[id as usize]
            .edges
            .iter()
            .map(|&(node, _)| node)
            .collect();
        for k in 0..self.map.platforms[id as usize].nodes.len() {
            let node = self.map.platforms[id as usize].nodes[k];
            if self.kind(node) & TAKE_OFF != 0 && !nodes.contains(&node) {
                nodes.push(node);
            }
        }
        nodes
    }

    /// Make sure the flight cache of a platform in one direction is there and good for this plan.
    /// A cache from an earlier plan is checked first: if a tile it read changed, it is made anew.
    fn flight_cache(&mut self, platform: u32, backward: bool) {
        let key = (platform, backward);
        let epoch = self.map.epoch;
        if let Some(cache) = self.map.flights.get(&key) {
            if cache.checked == epoch {
                return;
            }
            let (generation, tiles) = (cache.generation, cache.tiles.clone());
            for tile in tiles {
                self.check_tile(tile as usize);
            }
            if let Some(cache) = self.map.flights.get_mut(&key)
                && cache.generation == generation
            {
                cache.checked = epoch;
                return;
            }
        }
        let outer = self.begin_reading();
        let take_offs = self.take_offs(platform);
        let read = self.end_reading(outer);
        let generation = self.map.next_generation;
        self.map.next_generation += 1;
        for &tile in &read {
            self.add_reader(tile, Reader::Flights(platform, backward, generation));
        }
        let cache = FlightCache {
            generation,
            take_offs: take_offs.len(),
            landings: Vec::new(),
            landed: FxHashSet::default(),
            search: (!take_offs.is_empty()).then(|| FlightSearch {
                own: Some(platform),
                backward,
                budget: self.model.full_tank(),
                waiting: take_offs,
                ..FlightSearch::default()
            }),
            done: false,
            tiles: read,
            checked: epoch,
        };
        self.map.flights.insert(key, cache);
    }

    /// The next landing of a platform's flights in one direction after `cursor`, that is not in
    /// `skip`. The landings come from its flight cache, and the search runs on only past the end
    /// of it. `generation` is the cache's the cursor counts in; when the cache was made anew, the
    /// cursor starts again.
    fn cached_landing(
        &mut self,
        platform: u32,
        backward: bool,
        cursor: &mut usize,
        generation: &mut u32,
        skip: &FxHashSet<u32>,
    ) -> Flight {
        let key = (platform, backward);
        loop {
            self.flight_cache(platform, backward);
            let cache = &self.map.flights[&key];
            if cache.generation != *generation {
                *generation = cache.generation;
                *cursor = 0;
            }
            let this = cache.generation;
            if *cursor < cache.landings.len() {
                let link = cache.landings[*cursor].clone();
                *cursor += 1;
                // The platform it lands on must still be the one it found.
                let landing = if backward { link.from() } else { link.to() };
                let now = self.platform_id(landing);
                let same = self
                    .map
                    .flights
                    .get(&key)
                    .is_some_and(|cache| cache.generation == this);
                if !same || now != link.to_platform || skip.contains(&now) {
                    continue;
                }
                self.stats.cached_landings += 1;
                return Flight::Landed(link);
            }
            if cache.done {
                return Flight::Done;
            }
            let cache = self.map.flights.get_mut(&key).unwrap();
            let Some(mut search) = cache.search.take() else {
                cache.done = true;
                return Flight::Done;
            };
            let landed = cache.landed.clone();
            let outer = self.begin_reading();
            let flight = self.next_landing(&mut search, &landed);
            let read = self.end_reading(outer);
            // A tile the search came to may have changed and taken the cache with it.
            let Some(cache) = self
                .map
                .flights
                .get_mut(&key)
                .filter(|cache| cache.generation == this)
            else {
                continue;
            };
            let new: Vec<u32> = read
                .into_iter()
                .filter(|tile| cache.tiles.insert(*tile))
                .collect();
            let paused = matches!(flight, Flight::Paused);
            match flight {
                Flight::Landed(link) => {
                    cache.landed.insert(link.to_platform);
                    cache.landings.push(link.clone());
                    // The plan counts the call that found it itself.
                    cache.search = Some(search);
                    self.map.platforms[link.to_platform as usize]
                        .landed_by
                        .push((platform, backward, this));
                }
                Flight::Paused => cache.search = Some(search),
                Flight::Done => cache.done = true,
            }
            for tile in new {
                self.add_reader(tile, Reader::Flights(platform, backward, this));
            }
            if paused {
                return Flight::Paused;
            }
        }
    }

    /// The next landing of a flight search: the next floor of a platform that is not the search's
    /// own and not in `skip`, in order of fuel, leaning toward the aim. The search keeps its state,
    /// so the next call goes on where this one stopped. Each link it returns runs forward, from
    /// take-off to landing, also for a backward search.
    ///
    /// A call looks at no more than `SLICE` nodes. If it finds no landing in them it returns
    /// `Flight::Paused`, and the next call goes on.
    fn next_landing(&mut self, search: &mut FlightSearch, skip: &FxHashSet<u32>) -> Flight {
        let started = Instant::now();
        let others_before = self.stats.tile_time + self.stats.platform_time;
        let flight = self.search_landing(search, skip);
        match &flight {
            Flight::Landed(_) => self.stats.landings += 1,
            Flight::Done => {
                self.stats.searches_done += 1;
                self.stats.done_nodes += search.reached.len;
            }
            Flight::Paused => {}
        }
        let others = self.stats.tile_time + self.stats.platform_time - others_before;
        self.stats.flight_time += started.elapsed().saturating_sub(others);
        flight
    }

    /// The fuel and time of a straight flight `dx` cells to the side and `dy` cells down (up if
    /// negative), the same as its steps of one cell would cost: diagonal steps as far as both
    /// directions go, then straight ones. Drift to the side is free during a burn, but the body
    /// moves sideways slower than it climbs, so a diagonal climb needs a little level flight. A
    /// fall is free; a diagonal fall needs some thrust to carry the body sideways.
    fn segment(&self, dx: i32, dy: i32) -> (u32, f32) {
        let model = self.model;
        let climb = (model.climb_fuel * FUEL_UNITS) as u32;
        let level = (model.level_fuel * FUEL_UNITS) as u32;
        let side = dx.unsigned_abs();
        let vertical = dy.unsigned_abs();
        let diagonal = side.min(vertical);
        let straight_side = side - diagonal;
        let straight_vertical = vertical - diagonal;
        let (diagonal_cost, vertical_cost) = if dy < 0 {
            (
                (climb + level * 3 / 10, model.climb_time),
                (climb, model.climb_time),
            )
        } else {
            ((level / 2, model.level_time), (0, model.fall_time))
        };
        let fuel = diagonal * diagonal_cost.0
            + straight_vertical * vertical_cost.0
            + straight_side * level;
        let time = diagonal as f32 * diagonal_cost.1
            + straight_vertical as f32 * vertical_cost.1
            + straight_side as f32 * model.level_time;
        (fuel, time)
    }

    /// The square of the air quadtree that holds a node, if the node is not blocked.
    fn square_at(&mut self, node: Node) -> Option<u32> {
        let (tile, i) = self.locate(node);
        let leaf = self.map.tiles[tile].leaf_of[i];
        (leaf != NO_LEAF).then_some(((tile as u32) << LEAF_BITS) | u32::from(leaf))
    }

    /// The first node and the side of a square, in world nodes.
    fn square(&self, key: u32) -> (Node, i32) {
        let tile = &self.map.tiles[(key >> LEAF_BITS) as usize];
        let (x, y, size, _) = tile.squares[(key & LEAF_MASK) as usize];
        (
            (tile.origin.0 + i32::from(x), tile.origin.1 + i32::from(y)),
            i32::from(size),
        )
    }

    /// Where the body is taken to be in a square: its middle.
    fn centre(&self, key: u32) -> Node {
        let ((x, y), size) = self.square(key);
        (x + size / 2, y + size / 2)
    }

    /// The squares that touch a square along a side, and those at its corners that the body can
    /// reach without squeezing past a corner.
    /// Make sure the neighbours of a square are stored with its tile. `scratch` is a buffer.
    fn neighbours(&mut self, key: u32, scratch: &mut Vec<u32>) {
        let tile = (key >> LEAF_BITS) as usize;
        let leaf = (key & LEAF_MASK) as usize;
        if self.map.tiles[tile].beside[leaf].is_some() {
            return;
        }
        self.find_neighbours(key, scratch);
        self.map.tiles[tile].beside[leaf] = Some(scratch.clone().into_boxed_slice());
    }

    /// What a square is: `SQUARE_FLOOR`, `SQUARE_WET`.
    fn what(&self, key: u32) -> u8 {
        self.map.tiles[(key >> LEAF_BITS) as usize].squares[(key & LEAF_MASK) as usize].3
    }

    /// The number of squares in the tile of a square.
    fn squares_in(&self, key: u32) -> usize {
        self.map.tiles[(key >> LEAF_BITS) as usize].squares.len()
    }

    fn find_neighbours(&mut self, key: u32, out: &mut Vec<u32>) {
        out.clear();
        let ((x0, y0), size) = self.square(key);
        let (x1, y1) = (x0 + size - 1, y0 + size - 1);
        let add = |planner: &mut Self, node: Node, out: &mut Vec<u32>| {
            if let Some(next) = planner.square_at(node)
                && out.last() != Some(&next)
                && !out.contains(&next)
            {
                out.push(next);
            }
        };
        for x in x0..=x1 {
            add(self, (x, y0 - 1), out);
            add(self, (x, y1 + 1), out);
        }
        for y in y0..=y1 {
            add(self, (x0 - 1, y), out);
            add(self, (x1 + 1, y), out);
        }
        for (corner, beside_x, beside_y) in [
            ((x0 - 1, y0 - 1), (x0 - 1, y0), (x0, y0 - 1)),
            ((x1 + 1, y0 - 1), (x1 + 1, y0), (x1, y0 - 1)),
            ((x0 - 1, y1 + 1), (x0 - 1, y1), (x0, y1 + 1)),
            ((x1 + 1, y1 + 1), (x1 + 1, y1), (x1, y1 + 1)),
        ] {
            if self.passable(beside_x) && self.passable(beside_y) {
                add(self, corner, out);
            }
        }
    }

    fn search_landing(&mut self, search: &mut FlightSearch, skip: &FxHashSet<u32>) -> Flight {
        let units = |fuel: f32| (fuel * FUEL_UNITS) as u32;
        let budget_units = units(search.budget);
        let backward = search.backward;
        self.flight_searches += 1;

        let mut landing = None;
        let mut paused = false;
        let mut slice = 0;
        let mut beside = Vec::new();
        // The square where the last call stopped is expanded first now.
        let mut pending = search.pending.take();
        loop {
            if slice == SLICE {
                paused = true;
                break;
            }
            let key = match pending.take() {
                Some(key) => key,
                None => {
                    let Some(Reverse((_, spent, key))) = search.queue.pop() else {
                        // Start: every take-off node at once, with no fuel spent.
                        if search.waiting.is_empty() {
                            break;
                        }
                        for edge in std::mem::take(&mut search.waiting) {
                            if let Some(key) = self.square_at(edge) {
                                let count = self.squares_in(key);
                                search.reached.set(key, count, (0, 0.0, key));
                                search.queue.push(Reverse((0, 0, key)));
                            }
                        }
                        continue;
                    };
                    // An entry left from before a cheaper way to the square was found.
                    if spent != search.reached.get(key).unwrap().0 {
                        continue;
                    }
                    self.flight_nodes += 1;
                    slice += 1;
                    if self.record {
                        self.searched.push(key);
                    }
                    // A floor is always a square of one node.
                    if self.what(key) & SQUARE_FLOOR != 0 {
                        let node = self.centre(key);
                        let platform = self.platform_id(node);
                        if Some(platform) != search.own && !skip.contains(&platform) {
                            search.pending = Some(key);
                            landing = Some((key, platform));
                            break;
                        }
                    }
                    key
                }
            };
            let (spent, time, _) = search.reached.get(key).unwrap();
            let here = self.centre(key);
            let wet = self.what(key) & SQUARE_WET != 0;
            // The neighbours stay with the tile; they are taken out while they are used.
            self.neighbours(key, &mut beside);
            let tile = (key >> LEAF_BITS) as usize;
            let leaf = (key & LEAF_MASK) as usize;
            let list = self.map.tiles[tile].beside[leaf].take().unwrap();
            for &next in list.iter() {
                let there = self.centre(next);
                let (dx, dy) = (there.0 - here.0, there.1 - here.1);
                // Backward, this move is the same move the other way round in the flight.
                let (move_fuel, move_time) = if backward {
                    self.segment(-dx, -dy)
                } else {
                    self.segment(dx, dy)
                };
                let next_fuel = spent + move_fuel;
                if next_fuel > budget_units
                    || search
                        .reached
                        .get(next)
                        .is_some_and(|(old, _, _)| old <= next_fuel)
                {
                    continue;
                }
                // Liquid slows the body.
                let next_time = time + if wet { move_time * 3.0 } else { move_time };
                let count = self.squares_in(next);
                search.reached.set(next, count, (next_fuel, next_time, key));
                // A square can be reached through the neighbours a tile around found, without a
                // look-up of its own tile, so its tile is noted here.
                if let Some(reading) = &mut self.reading {
                    reading.insert(next >> LEAF_BITS);
                }
                search.queue.push(Reverse((next_fuel, next_fuel, next)));
            }
            self.map.tiles[tile].beside[leaf] = Some(list);
        }

        let Some((landing, to_platform)) = landing else {
            return if paused { Flight::Paused } else { Flight::Done };
        };
        let (spent, time, _) = search.reached.get(landing).unwrap();
        let mut route = vec![self.centre(landing)];
        let mut key = landing;
        loop {
            let before = search.reached.get(key).unwrap().2;
            if before == key {
                break;
            }
            route.push(self.centre(before));
            key = before;
        }
        // The route runs from the search's take-off node to the landing. Backward, it is the
        // flight from the landing to there.
        route.reverse();
        if backward {
            route.reverse();
        }
        Flight::Landed(Link {
            route,
            to_platform,
            fuel: spent as f32 / FUEL_UNITS,
            time,
            walk: false,
        })
    }

    /// The way on foot from `from` to `to`, two nodes of one platform.
    fn walk_route(&mut self, from: Node, to: Node) -> Vec<Node> {
        let platform = self.platform_at(from);
        let mut before: FxHashMap<Node, Node> = FxHashMap::default();
        before.insert(from, from);
        let mut queue = VecDeque::from([from]);
        while let Some(node) = queue.pop_front() {
            if node == to {
                break;
            }
            for side in [-1, 1] {
                for rise in WALK_RISES {
                    let next = (node.0 + side, node.1 + rise);
                    if !before.contains_key(&next)
                        && self.platform_at(next) == platform
                        && self.can_step(node, next)
                    {
                        before.insert(next, node);
                        queue.push_back(next);
                    }
                }
            }
        }
        let mut route = vec![to];
        let mut node = to;
        while node != from {
            node = before[&node];
            route.push(node);
        }
        route.reverse();
        route
    }

    /// The floor node nearest `node` through open air, of any platform. A floor behind rock is not
    /// near, however close it is. The search ends where the loaded terrain ends.
    fn nearest_floor(&mut self, node: Node) -> Option<Node> {
        let mut seen: FxHashSet<Node> = FxHashSet::default();
        seen.insert(node);
        let mut queue = VecDeque::from([node]);
        while let Some(at) = queue.pop_front() {
            if self.is_floor(at) {
                return Some(at);
            }
            for (dx, dy) in STEPS {
                let next = (at.0 + dx, at.1 + dy);
                if self.passable(next) && seen.insert(next) {
                    queue.push_back(next);
                }
            }
        }
        None
    }

    /// The passable node nearest `node`, within `SNAP` cells: a point in rock moves out of it.
    fn snap(&mut self, node: Node) -> Option<Node> {
        let mut best = None;
        for dy in -SNAP..=SNAP {
            for dx in -SNAP..=SNAP {
                let candidate = (node.0 + dx, node.1 + dy);
                let distance = dx * dx + dy * dy;
                if best.is_none_or(|(d, _)| distance < d) && self.passable(candidate) {
                    best = Some((distance, candidate));
                }
            }
        }
        best.map(|(_, node)| node)
    }

    /// A plan from `start` to `goal`, both in pixels. `fuel` is what the tank holds now; it matters
    /// only when the body starts in the air.
    ///
    /// The nodes of the search are the edges of platforms. A platform links each place the body
    /// comes down on it to each of its edges, by a walk; an edge links to the platforms its flights
    /// land on. Two searches run by turns: one from the start toward the goal, and one backward
    /// from the goal toward the start. Each goes on from the node with the least distance to its
    /// aim plus cost of the move there. The plan is found where they come to the same platform. If
    /// the goal is shut in, the backward search runs out after a few platforms and the plan ends
    /// there, without a search through the rest of the world.
    pub fn plan(&mut self, start: (f32, f32), goal: (f32, f32), fuel: f32) -> Plan {
        let started = Instant::now();
        let mut plan = self.plan_inner(start, goal, fuel);
        self.stats.total_time = started.elapsed();
        (
            self.stats.map_tiles,
            self.stats.map_platforms,
            self.stats.map_flights,
        ) = self.map.size();
        plan.stats = self.stats;
        plan
    }

    fn plan_inner(&mut self, start: (f32, f32), goal: (f32, f32), fuel: f32) -> Plan {
        let Some(start_node) = self.snap(px_to_node(start.0, start.1)) else {
            return Plan::default();
        };
        let goal_node = px_to_node(goal.0, goal.1);
        let goal_floor = self
            .snap(goal_node)
            .and_then(|node| self.nearest_floor(node));

        /// A node a search came to: where it came down on a platform, or an edge.
        struct Visit {
            node: Node,
            /// The visit before, and the link between them. Forward the link runs from the visit
            /// before to this one; backward, from this one to the visit before.
            from: Option<(usize, Link)>,
            /// The time from where its side began, in seconds.
            cost: f32,
            /// For the body in the air at the start: its flights, a search of this plan only.
            search: Option<FlightSearch>,
            /// For a platform: its flights come from its flight cache, from `cursor` on, in the
            /// cache's `generation`.
            platform: Option<u32>,
            cursor: usize,
            generation: u32,
            /// The platforms its flights found.
            found: FxHashSet<u32>,
        }
        struct Side {
            backward: bool,
            aim: Node,
            visits: Vec<Visit>,
            /// The visit by which it came to each platform.
            entered: FxHashMap<u32, usize>,
            /// (priority, visit, what to do)
            queue: BinaryHeap<Reverse<(u32, usize, u8)>>,
            /// Nodes its flights looked at, and platforms it came to.
            work: usize,
        }
        /// Come down on a platform, or fly once more from an edge.
        const LAND: u8 = 0;
        const FLY: u8 = 1;
        let model = self.model;
        // About the time from a node to the aim: the Manhattan distance at walking speed. It is not
        // a bound: a fall is faster. The plan need not be the best, and this estimate leads the
        // search to the aim far more directly than a bound would.
        let distance =
            |node: Node, aim: Node, _backward: bool| manhattan(node, aim) as f32 * model.walk_time;
        let order = |value: f32| (value * 1000.0) as u32;
        let visit = |node: Node, from: Option<(usize, Link)>, cost: f32| Visit {
            node,
            from,
            cost,
            search: None,
            platform: None,
            cursor: 0,
            generation: u32::MAX,
            found: FxHashSet::default(),
        };

        // On the ground the body starts on its platform. In the air it starts where it is, as if
        // at an edge, with what is left in its tank.
        let on_ground = self
            .fall_from(start_node)
            .filter(|floor| floor.1 - start_node.1 <= 2);
        let first = on_ground.unwrap_or(start_node);
        let mut sides = [
            Side {
                backward: false,
                aim: goal_floor.unwrap_or(goal_node),
                visits: vec![visit(first, None, 0.0)],
                entered: FxHashMap::default(),
                queue: BinaryHeap::new(),
                work: 0,
            },
            Side {
                backward: true,
                aim: first,
                visits: Vec::new(),
                entered: FxHashMap::default(),
                queue: BinaryHeap::new(),
                work: 0,
            },
        ];
        if on_ground.is_some() {
            sides[0].queue.push(Reverse((0, 0, LAND)));
        } else {
            let budget = fuel.min(model.full_tank());
            sides[0].visits[0].search = Some(FlightSearch {
                budget,
                waiting: vec![first],
                ..FlightSearch::default()
            });
            sides[0].queue.push(Reverse((0, 0, FLY)));
        }
        // Without a floor under the goal there is nothing to search back from.
        if let Some(goal_floor) = goal_floor {
            sides[1].visits.push(visit(goal_floor, None, 0.0));
            sides[1].queue.push(Reverse((0, 0, LAND)));
        }

        let mut expanded = 0;
        // The visits where the searches met: (forward, backward).
        let mut met = None;
        loop {
            // A side that runs out ends the search: no way joins the start and the goal.
            if sides.iter().any(|side| side.queue.is_empty()) {
                break;
            }
            // The side that did less work goes on. A goal that is shut in so ends the backward side
            // with little work; with both open, the work stays even.
            let k = usize::from(sides[1].work < sides[0].work);
            let Some(Reverse((priority, v, item))) = sides[k].queue.pop() else {
                break;
            };
            let node = sides[k].visits[v].node;
            let so_far = sides[k].visits[v].cost;
            let aim = sides[k].aim;
            let backward = sides[k].backward;

            if item == FLY {
                let mut skip = sides[k].visits[v].found.clone();
                skip.extend(sides[k].entered.keys().copied());
                let looked_at = self.flight_nodes;
                let flight = match sides[k].visits[v].platform {
                    Some(platform) => {
                        let visit = &mut sides[k].visits[v];
                        let (mut cursor, mut generation) = (visit.cursor, visit.generation);
                        let flight = self.cached_landing(
                            platform,
                            backward,
                            &mut cursor,
                            &mut generation,
                            &skip,
                        );
                        let visit = &mut sides[k].visits[v];
                        (visit.cursor, visit.generation) = (cursor, generation);
                        flight
                    }
                    None => {
                        let mut search = sides[k].visits[v].search.take().unwrap();
                        let flight = self.next_landing(&mut search, &skip);
                        sides[k].visits[v].search = Some(search);
                        flight
                    }
                };
                sides[k].work += self.flight_nodes - looked_at + 1;
                let link = match flight {
                    Flight::Landed(link) => link,
                    Flight::Paused => {
                        // Go on later, at the same place in the order.
                        sides[k].queue.push(Reverse((priority, v, FLY)));
                        continue;
                    }
                    Flight::Done => continue,
                };
                sides[k].visits[v].found.insert(link.to_platform);
                // Another flight from this platform may be needed if this way leads nowhere.
                let tries = sides[k].visits[v].found.len() as f32;
                let again =
                    order(so_far + GREED * distance(node, aim, backward) + tries * RETRY_PENALTY);
                sides[k].queue.push(Reverse((again, v, FLY)));
                // Forward the search comes down where the flight lands; backward, where it took
                // off. The body walks on this platform between where it came and the take-off.
                let (came_to, take_off) = if backward {
                    (link.from(), link.to())
                } else {
                    (link.to(), link.from())
                };
                let walk = manhattan(node, take_off) as f32 * model.walk_time;
                let cost = walk
                    + link.time
                    + link.fuel / model.recharge
                    + model.risk(link.fuel)
                    + FLIGHT_COST;
                sides[k]
                    .visits
                    .push(visit(came_to, Some((v, link)), so_far + cost));
                let new = sides[k].visits.len() - 1;
                let priority = order(so_far + cost + GREED * distance(came_to, aim, backward));
                sides[k].queue.push(Reverse((priority, new, LAND)));
                continue;
            }

            // Come down on a platform.
            let platform = self.platform_id(node);
            if sides[k].entered.contains_key(&platform) {
                continue;
            }
            sides[k].entered.insert(platform, v);
            sides[k].work += 1;
            if let Some(&other) = sides[1 - k].entered.get(&platform) {
                // The two searches meet: the way joins them by a walk on this platform. The first
                // way found is the plan; a better one may exist, but looking for it costs far more.
                met = Some(if backward { (other, v) } else { (v, other) });
                break;
            }
            expanded += 1;

            // Fly from its take-off nodes: one search from all of them together, so the air
            // above the platform is searched once. The search and what it found stay in the
            // map's flight cache for later plans.
            self.flight_cache(platform, backward);
            let take_offs = self.map.flights[&(platform, backward)].take_offs;
            self.stats.take_off_nodes += take_offs;
            self.stats.searches_made += 1;
            if take_offs > 0 {
                sides[k].visits[v].platform = Some(platform);
                let priority = order(so_far + GREED * distance(node, aim, backward));
                sides[k].queue.push(Reverse((priority, v, FLY)));
            }
            // Steps on foot onto a platform beside this one, where a long floor was cut. A seam
            // can be walked both ways, so it serves the backward search too.
            for (from, to) in self.map.platforms[platform as usize].seams.clone() {
                let to_platform = self.platform_id(to);
                let (start, end) = if backward { (to, node) } else { (node, to) };
                let link = Link {
                    route: if backward {
                        vec![to, from]
                    } else {
                        vec![from, to]
                    },
                    to_platform,
                    fuel: 0.0,
                    time: (manhattan(start, end) + 1) as f32 * model.walk_time,
                    walk: true,
                };
                let cost = link.time;
                sides[k]
                    .visits
                    .push(visit(to, Some((v, link)), so_far + cost));
                let new = sides[k].visits.len() - 1;
                let priority = order(so_far + cost + GREED * distance(to, aim, backward));
                sides[k].queue.push(Reverse((priority, new, LAND)));
            }
        }

        let [forward, backward] = sides;
        let reached = met.is_some();
        // Without a way, the plan goes to the place nearest the goal in a straight line.
        let (forward_end, backward_end) = met.unwrap_or_else(|| {
            let nearest = (0..forward.visits.len())
                .min_by_key(|&i| manhattan(forward.visits[i].node, goal_node))
                .unwrap();
            (nearest, usize::MAX)
        });

        // The links from the start to where the searches met, in order.
        let mut links = Vec::new();
        let mut i = forward_end;
        while let Some((before, link)) = &forward.visits[i].from {
            links.push(link.clone());
            i = *before;
        }
        links.reverse();
        // On from there to the goal: the backward visits from where they met to the first.
        let mut i = backward_end;
        while i != usize::MAX
            && let Some((before, link)) = &backward.visits[i].from
        {
            links.push(link.clone());
            i = *before;
        }

        let mut legs = Vec::new();
        let mut at = forward.visits[0].node;
        for link in links {
            // Between links the body walks on the platform it is on.
            if at != link.from() {
                legs.push(Leg::Walk {
                    points: to_points(&self.walk_route(at, link.from())),
                });
            }
            at = link.to();
            legs.push(if link.walk {
                let same_platform = self.platform_at(link.from()) == self.platform_at(link.to());
                let route = if link.route.len() == 2 && same_platform {
                    self.walk_route(link.from(), link.to())
                } else {
                    link.route.clone()
                };
                Leg::Walk {
                    points: to_points(&route),
                }
            } else {
                // A flight's route is the centres of its squares.
                if self.record {
                    for &node in &link.route {
                        if let Some(key) = self.square_at(node) {
                            self.path_squares.push(key);
                        }
                    }
                }
                Leg::Fly {
                    points: to_points(&link.route),
                    fuel: link.fuel,
                }
            });
        }
        if let (true, Some(goal_floor)) = (reached, goal_floor)
            && at != goal_floor
        {
            legs.push(Leg::Walk {
                points: to_points(&self.walk_route(at, goal_floor)),
            });
        }
        // A walk to where the body already is says nothing.
        legs.retain(|leg| !matches!(leg, Leg::Walk { points } if points.len() < 2));
        Plan {
            legs,
            reached,
            expanded,
            flight_searches: self.flight_searches,
            flight_nodes: self.flight_nodes,
            stats: Stats::default(),
        }
    }

    /// Every floor node of the platforms this plan came to, in pixels, with its platform. For the
    /// debug overlay.
    pub fn debug_floors(&self) -> Vec<(i32, i32, u32)> {
        let epoch = self.map.epoch;
        self.map
            .platforms
            .iter()
            .enumerate()
            .filter(|(_, platform)| platform.alive && platform.checked == epoch)
            .flat_map(|(id, platform)| {
                platform.nodes.iter().map(move |&node| {
                    let (x, y) = node_to_px(node);
                    (x, y, id as u32)
                })
            })
            .collect()
    }

    /// The flights known to the flight caches this plan used: take-off and landing in pixels, and
    /// the fuel. For the debug overlay.
    pub fn debug_links(&self) -> Vec<DebugLink> {
        let epoch = self.map.epoch;
        let mut links: Vec<DebugLink> = self
            .map
            .flights
            .values()
            .filter(|cache| cache.checked == epoch)
            .flat_map(|cache| cache.landings.iter())
            .map(|link| (node_to_px(link.from()), node_to_px(link.to()), link.fuel))
            .collect();
        links.sort_by_key(|&(from, to, _)| (from, to));
        links.dedup_by_key(|&mut (from, to, _)| (from, to));
        links
    }
}

/// The squares of the air quadtree of a tile, from the kinds of its nodes. A square is one search
/// node: it is free of rock all through and of one kind, dry air or liquid. A square that is not
/// splits into four, down to single nodes. A floor node stays a square of its own, so landings and
/// take-offs keep their place. Returns, for each node, its square (`NO_LEAF` where blocked), and
/// each square as (x, y, side) in the tile.
fn build_squares(kinds: &[u8]) -> (Box<[u16]>, Vec<Square>) {
    // What can merge: dry air (1) or liquid (2), and no floor; 0 for everything else.
    let class = |kind: u8| -> u8 {
        if kind & FLOOR != 0 {
            0
        } else {
            match kind & KIND {
                FREE => 1,
                WET => 2,
                _ => 0,
            }
        }
    };
    // levels[k]: for each square of side 2^k, its class if all of it is that class, else 0.
    let mut levels: Vec<Vec<u8>> = vec![kinds.iter().map(|&kind| class(kind)).collect()];
    let mut side = TILE as usize;
    while side > 1 {
        let below = levels.last().unwrap();
        side /= 2;
        let mut level = vec![0u8; side * side];
        for j in 0..side {
            for i in 0..side {
                let wide = side * 2;
                let first = below[(j * 2) * wide + i * 2];
                let same = first != 0
                    && below[(j * 2) * wide + i * 2 + 1] == first
                    && below[(j * 2 + 1) * wide + i * 2] == first
                    && below[(j * 2 + 1) * wide + i * 2 + 1] == first;
                level[j * side + i] = if same { first } else { 0 };
            }
        }
        levels.push(level);
    }

    let mut leaf_of = vec![NO_LEAF; TILE_AREA].into_boxed_slice();
    let mut squares = Vec::new();
    // Squares to look at, largest first: (level, x, y) with x and y in units of that level.
    let mut stack = vec![(levels.len() - 1, 0usize, 0usize)];
    while let Some((k, i, j)) = stack.pop() {
        let side = 1usize << k;
        let per_row = TILE as usize >> k;
        let whole = levels[k][j * per_row + i] != 0;
        let single_open = k == 0 && kinds[j * TILE as usize + i] & KIND != BLOCKED;
        if whole || single_open {
            let id = squares.len() as u16;
            let kind = kinds[(j * side) * TILE as usize + i * side];
            let mut what = 0;
            if kind & FLOOR != 0 {
                what |= SQUARE_FLOOR;
            }
            if kind & KIND == WET {
                what |= SQUARE_WET;
            }
            squares.push(((i * side) as u8, (j * side) as u8, side as u8, what));
            for y in j * side..(j + 1) * side {
                for x in i * side..(i + 1) * side {
                    leaf_of[y * TILE as usize + x] = id;
                }
            }
        } else if k > 0 {
            for (di, dj) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
                stack.push((k - 1, i * 2 + di, j * 2 + dj));
            }
        }
    }
    (leaf_of, squares)
}

/// The Manhattan distance between two nodes, in cells.
fn manhattan(a: Node, b: Node) -> u32 {
    (a.0 - b.0).unsigned_abs() + (a.1 - b.1).unsigned_abs()
}

/// The nodes of a route in pixels, without those in the middle of a straight run.
fn to_points(route: &[Node]) -> Vec<(i32, i32)> {
    let mut route = route.to_vec();
    route.dedup();
    let mut points: Vec<(i32, i32)> = Vec::new();
    for (i, &node) in route.iter().enumerate() {
        let straight = i > 0
            && i + 1 < route.len()
            && (node.0 - route[i - 1].0, node.1 - route[i - 1].1)
                == (route[i + 1].0 - node.0, route[i + 1].1 - node.1);
        if !straight {
            points.push(node_to_px(node));
        }
    }
    points
}

fn ms(time: Duration) -> f64 {
    time.as_secs_f64() * 1000.0
}

fn write_points(out: &mut String, points: &[(i32, i32)]) {
    for (x, y) in points {
        write!(out, " {x},{y}").unwrap();
    }
}

/// A plan as text, for the mod (`nav.lua`). One line each:
/// - `plan <1 if it reaches the goal, else 0> <platforms expanded> <milliseconds the plan took>`
/// - `stats key=value ...`: what the plan cost. `read_time` is the time to find the terrain before
///   the plan, and `call_time` the time of the whole call up to here.
/// - `walk x,y x,y ...` or `fly <fuel> x,y x,y ...` for each leg, in order
pub fn plan_text(plan: &Plan, read_time: Duration, call_time: Duration) -> String {
    let mut out = String::new();
    let stats = &plan.stats;
    let legs = plan.legs.len();
    let flights = plan
        .legs
        .iter()
        .filter(|leg| matches!(leg, Leg::Fly { .. }))
        .count();
    write!(
        out,
        "plan {} {} {:.1}",
        u8::from(plan.reached),
        plan.expanded,
        ms(stats.total_time)
    )
    .unwrap();
    write!(
        out,
        "\nstats call_ms={:.3} grid_ms={:.3} plan_ms={:.3} tile_ms={:.3} platform_ms={:.3} \
         flight_ms={:.3} other_ms={:.3} tiles={} cells={} platforms={} platform_nodes={} \
         flight_searches={} flight_nodes={} expanded={} legs={legs} flights={flights} \
         platform_searches={} landings={} searches_run_out={} take_off_nodes={} \
         tiles_checked={} tiles_rebuilt={} check_ms={:.3} cached_landings={} map_tiles={} \
         map_platforms={} map_flights={}",
        ms(call_time),
        ms(read_time),
        ms(stats.total_time),
        ms(stats.tile_time),
        ms(stats.platform_time),
        ms(stats.flight_time),
        ms(stats.other_time()),
        stats.tiles,
        stats.cells(),
        stats.platforms,
        stats.platform_nodes,
        plan.flight_searches,
        plan.flight_nodes,
        plan.expanded,
        stats.searches_made,
        stats.landings,
        stats.searches_done,
        stats.take_off_nodes,
        stats.tiles_checked,
        stats.tiles_rebuilt,
        ms(stats.check_time),
        stats.cached_landings,
        stats.map_tiles,
        stats.map_platforms,
        stats.map_flights,
    )
    .unwrap();
    for leg in &plan.legs {
        match leg {
            Leg::Walk { points } => {
                out.push_str("\nwalk");
                write_points(&mut out, points);
            }
            Leg::Fly { points, fuel } => {
                write!(out, "\nfly {fuel:.2}").unwrap();
                write_points(&mut out, points);
            }
        }
    }
    out
}

impl<T: Terrain> Planner<'_, T> {
    /// What the planner looked at, as text lines to add to `plan_text`: `floor <platform> x,y ...`
    /// for each platform seen, and `link <fuel> x,y x,y` for each flight worked out. After
    /// `record_squares`, also `searched left,top,side ...` for the squares of the air quadtree the
    /// flight searches expanded, and `pathsquares left,top,side ...` for those the plan's flights
    /// pass through, in order.
    pub fn debug_text(&self) -> String {
        let mut out = String::new();
        let mut floors = self.debug_floors();
        floors.sort_by_key(|&(_, _, id)| id);
        let mut platform = None;
        for (x, y, id) in floors {
            if platform != Some(id) {
                platform = Some(id);
                write!(out, "\nfloor {id}").unwrap();
            }
            write!(out, " {x},{y}").unwrap();
        }
        for (from, to, fuel) in self.debug_links() {
            write!(out, "\nlink {fuel:.2}").unwrap();
            write_points(&mut out, &[from, to]);
        }
        if self.record {
            let mut searched = self.searched.clone();
            searched.sort_unstable();
            searched.dedup();
            out.push_str("\nsearched");
            self.write_squares(&mut out, &searched);
            let mut path = self.path_squares.clone();
            path.dedup();
            out.push_str("\npathsquares");
            self.write_squares(&mut out, &path);
        }
        out
    }

    /// Squares as ` left,top,side` each, in pixels: the area of the body's positions in them. A
    /// node's position is the middle of its area, which is `CELL` pixels square.
    fn write_squares(&self, out: &mut String, keys: &[u32]) {
        for &key in keys {
            let ((x, y), side) = self.square(key);
            write!(out, " {},{},{}", x * CELL - CELL / 2, y * CELL, side * CELL).unwrap();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;

    /// Terrain from a rule over pixels: a cell is solid when its top left pixel is. Like the
    /// loaded part of a world, it ends: past `LOADED` pixels from the origin nothing is known.
    struct Map<F: Fn(i32, i32) -> bool>(F);

    /// About the area the engine keeps loaded around a player.
    const LOADED: i32 = 4096;

    impl<F: Fn(i32, i32) -> bool> Terrain for Map<F> {
        fn cell(&self, cx: i32, cy: i32) -> Cell {
            if (cx * CELL).abs() > LOADED || (cy * CELL).abs() > LOADED {
                Cell::Unknown
            } else if (self.0)(cx * CELL, cy * CELL) {
                Cell::Solid
            } else {
                Cell::Open
            }
        }
    }

    fn plan_in(solid: impl Fn(i32, i32) -> bool, start: (f32, f32), goal: (f32, f32)) -> Plan {
        let map = Map(solid);
        let mut nav = NavMap::new(FlightModel::player(3.0));
        let mut planner = Planner::new(&map, &mut nav);
        planner.plan(start, goal, 3.0)
    }

    fn flights(plan: &Plan) -> Vec<f32> {
        plan.legs
            .iter()
            .filter_map(|leg| match leg {
                Leg::Fly { fuel, .. } => Some(*fuel),
                Leg::Walk { .. } => None,
            })
            .collect()
    }

    fn last_point(plan: &Plan) -> (i32, i32) {
        match plan.legs.last().expect("a plan with legs") {
            Leg::Walk { points } | Leg::Fly { points, .. } => *points.last().unwrap(),
        }
    }

    #[test]
    fn a_flat_floor_is_one_walk() {
        // Ground from y 100 down. The body stands with its feet at y 99.
        let plan = plan_in(|_, y| y >= 100, (0.0, 96.0), (400.0, 96.0));
        assert!(plan.reached);
        assert_eq!(plan.legs.len(), 1, "{:?}", plan.legs);
        assert!(matches!(plan.legs[0], Leg::Walk { .. }));
        assert_eq!(last_point(&plan).0, 400);
    }

    /// Two floors at y 100 with a pit between x 200 and `200 + gap`, `depth` px deep.
    fn pit(gap: i32, depth: i32) -> impl Fn(i32, i32) -> bool {
        move |x, y| {
            if (200..200 + gap).contains(&x) {
                y >= 100 + depth
            } else {
                y >= 100
            }
        }
    }

    #[test]
    fn a_gap_within_one_tank_is_flown() {
        let plan = plan_in(pit(300, 2000), (100.0, 96.0), (600.0, 96.0));
        assert!(plan.reached, "{:?}", plan.legs);
        let flights = flights(&plan);
        assert_eq!(flights.len(), 1, "{:?}", plan.legs);
        // 300 px of level flight is about half a tank.
        assert!((1.2..2.0).contains(&flights[0]), "fuel {}", flights[0]);
    }

    #[test]
    fn the_debug_text_has_the_squares_of_the_flight() {
        let map = Map(pit(300, 2000));
        let mut nav = NavMap::new(FlightModel::player(3.0));
        let mut planner = Planner::new(&map, &mut nav);
        planner.record_squares();
        let plan = planner.plan((100.0, 96.0), (600.0, 96.0), 3.0);
        assert!(plan.reached);
        let text = planner.debug_text();
        let squares = |name: &str| -> Vec<(i32, i32, i32)> {
            let line = text
                .lines()
                .find(|line| line.starts_with(name))
                .unwrap_or_else(|| panic!("no {name} line in {text}"));
            line.split(' ')
                .skip(1)
                .map(|square| {
                    let v: Vec<i32> = square.split(',').map(|n| n.parse().unwrap()).collect();
                    (v[0], v[1], v[2])
                })
                .collect()
        };
        let path = squares("pathsquares ");
        let searched = squares("searched ");
        assert!(path.len() >= 2 && searched.len() >= path.len());
        // Over the pit, the flight goes through squares larger than one node. Beside the pit, they
        // are all above the floor.
        assert!(path.iter().any(|&(_, _, side)| side > CELL));
        assert!(
            path.iter()
                .filter(|&&(left, _, side)| left + side <= 200 || left >= 500)
                .all(|&(_, top, side)| top + side <= 100),
            "{path:?}"
        );
        assert!(
            path.iter()
                .all(|&(_, _, side)| (side as u32).is_power_of_two())
        );
    }

    #[test]
    fn a_gap_too_wide_for_one_tank_is_not_crossed() {
        // 700 px is more than pulsing can cover, and the pit has no floor within reach.
        let started = Instant::now();
        let plan = plan_in(pit(700, 2000), (100.0, 96.0), (1000.0, 96.0));
        println!(
            "no way across: {:?}, {} platforms expanded, {} flight searches, {} flight nodes",
            started.elapsed(),
            plan.expanded,
            plan.flight_searches,
            plan.flight_nodes
        );
        assert!(!plan.reached, "{:?}", plan.legs);
        assert!(flights(&plan).is_empty(), "{:?}", plan.legs);
    }

    #[test]
    fn a_wide_gap_is_crossed_by_way_of_its_floor() {
        // The same gap, but the pit is 100 px deep: down, across on foot, and up the far side.
        let plan = plan_in(pit(700, 100), (100.0, 96.0), (1000.0, 96.0));
        assert!(plan.reached, "{:?}", plan.legs);
        assert_eq!(flights(&plan).len(), 2, "{:?}", plan.legs);
    }

    /// A shaft 80 px wide from y 0 down to a floor at y 320, with the goal floor at y 0 on the
    /// right. With `ledge`, a ledge sticks out from the left wall half way up.
    fn shaft(ledge: bool) -> impl Fn(i32, i32) -> bool {
        move |x, y| {
            if y >= 320 {
                return true;
            }
            if ledge && (0..12).contains(&x) && (160..164).contains(&y) {
                return true;
            }
            // Left wall, and the right wall below the goal floor.
            x < 0 || (x >= 80 && y >= 0)
        }
    }

    #[test]
    fn a_tall_shaft_needs_a_ledge() {
        // 320 px is more than one tank climbs.
        let without = plan_in(shaft(false), (40.0, 316.0), (200.0, -4.0));
        assert!(!without.reached, "{:?}", without.legs);

        let with = plan_in(shaft(true), (40.0, 316.0), (200.0, -4.0));
        assert!(with.reached, "{:?}", with.legs);
        assert_eq!(flights(&with).len(), 2, "{:?}", with.legs);
    }

    #[test]
    fn a_drop_costs_almost_no_fuel() {
        // A cliff: high ground on the left at y 100, low ground on the right at y 500.
        let world = |x: i32, y: i32| if x < 200 { y >= 100 } else { y >= 500 };
        let plan = plan_in(world, (100.0, 96.0), (400.0, 496.0));
        assert!(plan.reached, "{:?}", plan.legs);
        let flights = flights(&plan);
        assert_eq!(flights.len(), 1);
        assert!(flights[0] < 0.2, "fuel {}", flights[0]);
    }

    #[test]
    fn a_goal_across_a_gap_with_ledges_above_is_reached() {
        // Across a gap, with many small floating ledges above it. The flights may land on ledges
        // in the way; a plan need not be the best one.
        let world = |x: i32, y: i32| {
            let islands = y < 60 && x.rem_euclid(64) < 16 && y.rem_euclid(48) < 4;
            islands || pit(300, 2000)(x, y)
        };
        let map = Map(world);
        let mut nav = NavMap::new(FlightModel::player(3.0));
        let mut planner = Planner::new(&map, &mut nav);
        let plan = planner.plan((100.0, 96.0), (600.0, 96.0), 3.0);
        assert!(plan.reached, "{:?}", plan.legs);
        assert_walkable(&world, &plan);
    }

    #[test]
    fn a_goal_under_the_floor_is_reached_the_long_way_round() {
        // The body stands on a slab with the goal straight below it. The slab ends 700 px to the
        // left and goes on far to the right. Small ledges above tempt the search to stay near.
        let world = |x: i32, y: i32| {
            let slab = (100..200).contains(&y) && (-700..4000).contains(&x);
            let ledges = y < 60 && x.rem_euclid(96) < 24 && y.rem_euclid(40) < 4;
            slab || ledges || y >= 400
        };
        let map = Map(world);
        let mut nav = NavMap::new(FlightModel::player(3.0));
        let mut planner = Planner::new(&map, &mut nav);
        let started = Instant::now();
        let plan = planner.plan((0.0, 96.0), (0.0, 396.0), 3.0);
        println!("long way probe: {:?}", plan.stats);
        println!(
            "long way round: {:?}, {} platforms expanded, {} flight searches, {} flight nodes, {} legs",
            started.elapsed(),
            plan.expanded,
            plan.flight_searches,
            plan.flight_nodes,
            plan.legs.len()
        );
        // Round either end of the slab; the plan need not take the nearer one.
        assert!(plan.reached, "{:?}", plan.legs);
        assert_eq!(last_point(&plan), (0, 398));
        assert_walkable(&world, &plan);
    }

    #[test]
    fn a_step_of_two_cells_is_walked() {
        // The floor rises 8 px at x 200: one platform, no flight.
        let world = |x: i32, y: i32| if x < 200 { y >= 100 } else { y >= 92 };
        let plan = plan_in(world, (100.0, 96.0), (300.0, 88.0));
        assert!(plan.reached, "{:?}", plan.legs);
        assert!(flights(&plan).is_empty(), "{:?}", plan.legs);
    }

    #[test]
    fn a_flight_bends_around_rock_in_the_air() {
        // A gap of 200 px between two floors, with a block of rock in the air across the straight
        // line: from 40 px above the floors down to 40 px below them. The flight goes over it.
        let world = |x: i32, y: i32| {
            let block = (280..320).contains(&x) && (60..140).contains(&y);
            block || pit(200, 2000)(x, y)
        };
        let plan = plan_in(world, (100.0, 96.0), (500.0, 96.0));
        assert!(plan.reached, "{:?}", plan.legs);
        let over = plan.legs.iter().any(|leg| match leg {
            Leg::Fly { points, .. } => points.iter().any(|&(_, y)| y < 60),
            Leg::Walk { .. } => false,
        });
        assert!(over, "did not go over the block: {:?}", plan.legs);
        assert_walkable(&world, &plan);
    }

    /// Whether no flight of a plan passes through rock.
    fn assert_walkable(world: &impl Fn(i32, i32) -> bool, plan: &Plan) {
        for leg in &plan.legs {
            let Leg::Fly { points, .. } = leg else {
                continue;
            };
            for pair in points.windows(2) {
                let ((ax, ay), (bx, by)) = (pair[0], pair[1]);
                let steps = (ax - bx).abs().max((ay - by).abs()).max(1);
                for i in 0..=steps {
                    let x = ax + (bx - ax) * i / steps;
                    let y = ay + (by - ay) * i / steps;
                    assert!(
                        !world(x, y - 2),
                        "flight through rock at {x},{y}: {points:?}"
                    );
                }
            }
        }
    }

    #[test]
    fn a_goal_in_the_air_beside_a_ledge_takes_the_ledge() {
        // A ledge sticks out from a wall at y 300. The goal is in the air beside it, over a deep
        // pit; straight down from the goal there is no floor within reach.
        let world = |x: i32, y: i32| {
            let ground = y >= 100 && x < 200;
            let wall = x >= 600;
            let ledge = (560..600).contains(&x) && (300..304).contains(&y);
            ground || wall || ledge
        };
        let plan = plan_in(world, (100.0, 96.0), (540.0, 290.0));
        assert!(plan.reached, "{:?}", plan.legs);
        let (x, y) = last_point(&plan);
        assert!(
            (560..600).contains(&x) && y < 300,
            "did not end on the ledge: {:?}",
            plan.legs
        );
    }

    #[test]
    fn a_hole_in_the_ceiling_far_along_the_floor_is_the_way_up() {
        // A floor at y 100 and a ceiling slab from y 0 to 20 above it, both from x -2500 to 2500,
        // with walls at the ends. The only way up is a hole in the slab at x 1000, 2500 px from
        // the start: far more than one tank flies, but a walk and then a short climb.
        let world = |x: i32, y: i32| {
            let walls = !(-2500..2500).contains(&x);
            let slab = (0..20).contains(&y) && !(1000..1040).contains(&x);
            walls || slab || y >= 100
        };
        let started = Instant::now();
        let plan = plan_in(world, (-1500.0, 96.0), (-1500.0, -4.0));
        println!(
            "hole far along: {:?}, {} platforms expanded, {} flight searches, {} flight nodes",
            started.elapsed(),
            plan.expanded,
            plan.flight_searches,
            plan.flight_nodes
        );
        assert!(plan.reached, "{:?}", plan.legs);
        let through_hole = plan.legs.iter().any(|leg| match leg {
            Leg::Fly { points, .. } => points.iter().any(|&(x, _)| (996..1044).contains(&x)),
            Leg::Walk { .. } => false,
        });
        assert!(through_hole, "did not go through the hole: {:?}", plan.legs);
    }

    #[test]
    fn a_wall_is_flown_over() {
        // A wall 100 px tall on flat ground.
        let world = |x: i32, y: i32| y >= 100 || ((300..320).contains(&x) && y >= 0);
        let plan = plan_in(world, (100.0, 96.0), (500.0, 96.0));
        assert!(plan.reached, "{:?}", plan.legs);
        assert!(!flights(&plan).is_empty());
        let over = plan.legs.iter().any(|leg| match leg {
            Leg::Fly { points, .. } => points.iter().any(|&(_, y)| y < 0),
            Leg::Walk { .. } => false,
        });
        assert!(over, "did not go over the wall: {:?}", plan.legs);
    }

    #[test]
    fn a_start_in_the_air_uses_the_fuel_left() {
        // Over a wide pit with the far floor 200 px away. Enough fuel reaches it; a little does not.
        let map = Map(pit(600, 2000));
        let mut nav = NavMap::new(FlightModel::player(3.0));
        let mut planner = Planner::new(&map, &mut nav);
        let enough = planner.plan((600.0, 60.0), (900.0, 96.0), 3.0);
        assert!(enough.reached, "{:?}", enough.legs);

        let mut nav = NavMap::new(FlightModel::player(3.0));
        let mut planner = Planner::new(&map, &mut nav);
        let little = planner.plan((600.0, 60.0), (900.0, 96.0), 0.3);
        assert!(!little.reached, "{:?}", little.legs);
    }

    #[test]
    fn unknown_terrain_is_not_entered() {
        struct Edge;
        impl Terrain for Edge {
            fn cell(&self, cx: i32, cy: i32) -> Cell {
                if cx * CELL >= 300 || (cx * CELL).abs() > LOADED {
                    Cell::Unknown
                } else if cy * CELL >= 100 {
                    Cell::Solid
                } else {
                    Cell::Open
                }
            }
        }
        let mut nav = NavMap::new(FlightModel::player(3.0));
        let mut planner = Planner::new(&Edge, &mut nav);
        let plan = planner.plan((100.0, 96.0), (600.0, 96.0), 3.0);
        assert!(!plan.reached);
    }

    #[test]
    fn a_plan_in_caves_stays_bounded() {
        // Blocks of rock on a 64 px grid, about a third of them, with the goal far away.
        let world = |x: i32, y: i32| {
            if x.abs() < 64 && (0..64).contains(&y) {
                return false;
            }
            if x.abs() < 64 && (64..128).contains(&y) {
                return true;
            }
            let h =
                ((x >> 6) as u32).wrapping_mul(2654435761) ^ ((y >> 6) as u32).wrapping_mul(40503);
            h % 100 < 35
        };
        let map = Map(world);
        let mut nav = NavMap::new(FlightModel::player(3.0));
        let mut planner = Planner::new(&map, &mut nav);
        let started = Instant::now();
        let plan = planner.plan((0.0, 60.0), (3000.0, -2000.0), 3.0);
        println!("cave probe: {:?}", plan.stats);
        println!(
            "cave plan: {:?}, {} platforms expanded, {} flight searches, {} flight nodes, {} legs, reached {}",
            started.elapsed(),
            plan.expanded,
            plan.flight_searches,
            plan.flight_nodes,
            plan.legs.len(),
            plan.reached
        );
        assert!(started.elapsed().as_secs() < 10);
    }

    /// The same plan again with the same map takes its flights from the map's cache, walks no
    /// platform again, and comes out the same.
    #[test]
    fn a_plan_again_uses_the_map() {
        let map = Map(pit(300, 2000));
        let mut nav = NavMap::new(FlightModel::player(3.0));
        let first = Planner::new(&map, &mut nav).plan((100.0, 96.0), (600.0, 96.0), 3.0);
        let again = Planner::new(&map, &mut nav).plan((100.0, 96.0), (600.0, 96.0), 3.0);
        assert!(first.reached && again.reached);
        assert_eq!(first.legs, again.legs);
        assert_eq!(again.stats.tiles_rebuilt, 0);
        assert!(again.stats.cached_landings > 0, "{:?}", again.stats);
        // The two sides of the plan can take turns in another order, as cached landings cost no
        // search, so the plan may look at some new ground; but far less than the first time.
        assert!(again.stats.platforms == 0, "{:?}", again.stats);
        assert!(
            again.stats.tiles < first.stats.tiles / 2,
            "{:?}",
            again.stats
        );
        assert!(again.flight_nodes < first.flight_nodes / 2);
    }

    /// A wall that comes up between plans is seen by the next plan, and so is a wall that goes.
    #[test]
    fn the_map_sees_terrain_change() {
        let wall = std::cell::Cell::new(false);
        // A floor at y 100, and a wall at x 300 from the top of the world down to it.
        let map = Map(|x, y| y >= 100 || (wall.get() && (300..316).contains(&x)));
        let mut nav = NavMap::new(FlightModel::player(3.0));
        let mut plan = || Planner::new(&map, &mut nav).plan((100.0, 96.0), (600.0, 96.0), 3.0);

        let open = plan();
        assert!(open.reached);
        wall.set(true);
        let walled = plan();
        assert!(!walled.reached, "{:?}", walled.legs);
        assert!(walled.stats.tiles_rebuilt > 0);
        wall.set(false);
        let opened = plan();
        assert!(opened.reached, "{:?}", opened.legs);
        assert_eq!(opened.legs, open.legs);
    }

    /// Many plans in caves that change between them: with one map kept through all of them, each
    /// finds a way exactly when a new map does.
    #[test]
    fn a_kept_map_finds_what_a_new_one_finds() {
        // Which block of the caves is flipped now: rock to air or air to rock.
        let flipped = std::cell::Cell::new((i32::MAX, i32::MAX));
        let world = |x: i32, y: i32| {
            if x.abs() < 64 && (0..64).contains(&y) {
                return false;
            }
            if x.abs() < 64 && (64..128).contains(&y) {
                return true;
            }
            let block = (x >> 6, y >> 6);
            let h =
                (block.0 as u32).wrapping_mul(2654435761) ^ (block.1 as u32).wrapping_mul(40503);
            (h % 100 < 40) != (block == flipped.get())
        };
        let map = Map(world);
        let mut kept = NavMap::new(FlightModel::player(3.0));
        let mut seed = 12345u32;
        let mut random = |range: i32| {
            seed = seed.wrapping_mul(1103515245).wrapping_add(12345);
            ((seed >> 8) % (2 * range as u32)) as i32 - range
        };
        let (mut agree, mut reached) = (0, 0);
        for round in 0..60 {
            if round % 3 == 0 {
                flipped.set((random(12), random(12)));
            }
            let start = (random(700) as f32, random(700) as f32);
            let goal = (random(700) as f32, random(700) as f32);
            let with_kept = Planner::new(&map, &mut kept).plan(start, goal, 3.0);
            let mut fresh = NavMap::new(FlightModel::player(3.0));
            let with_new = Planner::new(&map, &mut fresh).plan(start, goal, 3.0);
            assert_eq!(
                with_kept.reached, with_new.reached,
                "round {round}: {start:?} to {goal:?}"
            );
            agree += 1;
            reached += usize::from(with_new.reached);
        }
        println!("kept map: {agree} plans agree, {reached} reached");
        assert!(reached > 5, "too few plans reach their goal to test much");
    }
}
