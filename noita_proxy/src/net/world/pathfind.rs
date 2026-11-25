//! A coarse path search over the terrain the proxy knows, for the notplayer AI.
//!
//! The world is cut into square nodes of `NODE_SIZE` pixels. Each node is classed from its pixels
//! as open, liquid, closed or unknown, and A* runs over the nodes with eight neighbours. A search
//! that does not reach the goal within `MAX_EXPANDED` nodes returns the path to the node it found
//! nearest the goal, so the notplayer still moves the right way and asks again from there.

use std::cmp::Reverse;
use std::collections::BinaryHeap;

use rustc_hash::{FxHashMap, FxHashSet};

use super::world_model::{CHUNK_SIZE, ChunkCoord, ChunkData, chunk::PixelFlags};
use crate::net::{CellType, LiquidType};

/// Side of a node in pixels.
pub(crate) const NODE_SIZE: i32 = 16;
const NODES_PER_CHUNK: i32 = CHUNK_SIZE as i32 / NODE_SIZE;
const NODES_IN_CHUNK: usize = (NODES_PER_CHUNK * NODES_PER_CHUNK) as usize;
const NODE_AREA: usize = (NODE_SIZE * NODE_SIZE) as usize;
const CHUNK_AREA: usize = CHUNK_SIZE * CHUNK_SIZE;

/// A node with more closed pixels than this is closed: the notplayer does not fit through it.
const MAX_CLOSED_PIXELS: usize = NODE_AREA / 4;

/// Cost of a straight and of a diagonal step through an open node. Liquid and unknown nodes cost
/// that much more, so a known dry route is taken when it is not much longer.
const STEP_COST: u32 = 10;
const DIAGONAL_COST: u32 = 14;
const LIQUID_FACTOR: u32 = 3;
const UNKNOWN_FACTOR: u32 = 4;

/// The most nodes one search expands. It bounds the time a search takes on the net thread.
pub(crate) const MAX_EXPANDED: usize = 20_000;

/// The most waypoints sent back. The AI asks again every few seconds, so only the start matters.
pub(crate) const MAX_WAYPOINTS: usize = 48;

/// The material table of `WorldManager`: durability, hardness, cell type and colour by id.
pub(crate) type Materials = FxHashMap<u16, (u32, u32, CellType, u32)>;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Node {
    Open,
    Liquid,
    Closed,
    Unknown,
}

impl Node {
    /// How many times the cost of an open node it costs to enter, or None when it cannot be entered.
    fn cost_factor(self) -> Option<u32> {
        match self {
            Node::Open => Some(1),
            Node::Liquid => Some(LIQUID_FACTOR),
            Node::Unknown => Some(UNKNOWN_FACTOR),
            Node::Closed => None,
        }
    }
}

// Indices into the per-node pixel counts.
const OPEN: usize = 0;
const LIQUID: usize = 1;
const CLOSED: usize = 2;
const UNKNOWN: usize = 3;

fn pixel_kind(flags: PixelFlags, material: u16, materials: &Materials) -> usize {
    if flags == PixelFlags::Unknown {
        return UNKNOWN;
    }
    // Air. Box2D bodies are also sent as air, which suits them: they move or break.
    if material == 0 {
        return OPEN;
    }
    match materials.get(&material).map(|stats| &stats.2) {
        Some(CellType::Gas | CellType::Fire) => OPEN,
        Some(CellType::Liquid(LiquidType::Liquid)) => LIQUID,
        Some(
            CellType::Solid
            | CellType::Liquid(LiquidType::Static)
            | CellType::Liquid(LiquidType::Sand),
        ) => CLOSED,
        Some(CellType::Invalid) | None => UNKNOWN,
    }
}

fn node_from_counts(counts: [usize; 4]) -> Node {
    if counts[CLOSED] > MAX_CLOSED_PIXELS {
        Node::Closed
    } else if counts[UNKNOWN] > NODE_AREA / 2 {
        Node::Unknown
    } else if counts[LIQUID] > NODE_AREA / 2 {
        Node::Liquid
    } else {
        Node::Open
    }
}

/// The nodes of one chunk, row by row. A chunk the proxy does not have is all unknown.
fn classify_chunk(data: Option<&ChunkData>, materials: &Materials) -> [Node; NODES_IN_CHUNK] {
    let Some(data) = data else {
        return [Node::Unknown; NODES_IN_CHUNK];
    };

    let mut counts = [[0usize; 4]; NODES_IN_CHUNK];
    let mut offset = 0;

    'runs: for (length, pixel) in data.pixel_runs() {
        let kind = pixel_kind(pixel.flags, pixel.material, materials);
        for _ in 0..length {
            if offset >= CHUNK_AREA {
                break 'runs;
            }
            let x = (offset % CHUNK_SIZE) as i32;
            let y = (offset / CHUNK_SIZE) as i32;
            let node = (y / NODE_SIZE * NODES_PER_CHUNK + x / NODE_SIZE) as usize;
            counts[node][kind] += 1;
            offset += 1;
        }
    }

    let mut nodes = [Node::Unknown; NODES_IN_CHUNK];
    for (node, mut count) in nodes.iter_mut().zip(counts) {
        // Pixels after the last run are not known.
        count[UNKNOWN] += NODE_AREA - count.iter().sum::<usize>();
        *node = node_from_counts(count);
    }
    nodes
}

/// Nodes by node coordinates, classed one chunk at a time as the search reaches them.
struct Grid<'a, F> {
    chunk_data: F,
    materials: &'a Materials,
    chunks: FxHashMap<ChunkCoord, [Node; NODES_IN_CHUNK]>,
}

impl<F: Fn(ChunkCoord) -> Option<ChunkData>> Grid<'_, F> {
    fn node(&mut self, (x, y): (i32, i32)) -> Node {
        let chunk = ChunkCoord(x.div_euclid(NODES_PER_CHUNK), y.div_euclid(NODES_PER_CHUNK));
        let nodes = self
            .chunks
            .entry(chunk)
            .or_insert_with(|| classify_chunk((self.chunk_data)(chunk).as_ref(), self.materials));
        let index = y.rem_euclid(NODES_PER_CHUNK) * NODES_PER_CHUNK + x.rem_euclid(NODES_PER_CHUNK);
        nodes[index as usize]
    }
}

fn to_node((x, y): (i32, i32)) -> (i32, i32) {
    (x.div_euclid(NODE_SIZE), y.div_euclid(NODE_SIZE))
}

fn node_center((x, y): (i32, i32)) -> (i32, i32) {
    (x * NODE_SIZE + NODE_SIZE / 2, y * NODE_SIZE + NODE_SIZE / 2)
}

/// Octile distance in step costs. Every node costs at least an open one, so it never overestimates.
fn heuristic(a: (i32, i32), b: (i32, i32)) -> u32 {
    let dx = a.0.abs_diff(b.0);
    let dy = a.1.abs_diff(b.1);
    STEP_COST * (dx + dy) - (2 * STEP_COST - DIAGONAL_COST) * dx.min(dy)
}

const NEIGHBOURS: [(i32, i32); 8] = [
    (1, 0),
    (-1, 0),
    (0, 1),
    (0, -1),
    (1, 1),
    (1, -1),
    (-1, 1),
    (-1, -1),
];

/// Waypoints in world pixels from `start` towards `goal`, not including the start. Empty when the
/// notplayer is already at the goal node or no node nearer the goal can be reached.
///
/// `chunk_data` gives the terrain of a chunk, or None when it is not known. The start and goal
/// nodes always count as open: the notplayer and its target stand in them, partly in terrain.
pub(crate) fn find_path<F: Fn(ChunkCoord) -> Option<ChunkData>>(
    start: (i32, i32),
    goal: (i32, i32),
    chunk_data: F,
    materials: &Materials,
) -> Vec<(i32, i32)> {
    let start_node = to_node(start);
    let goal_node = to_node(goal);
    let mut grid = Grid {
        chunk_data,
        materials,
        chunks: FxHashMap::default(),
    };
    let mut node_at = |node: (i32, i32)| {
        if node == start_node || node == goal_node {
            Node::Open
        } else {
            grid.node(node)
        }
    };

    let mut queue = BinaryHeap::new();
    let mut cost_to = FxHashMap::default();
    let mut came_from = FxHashMap::default();
    let mut done = FxHashSet::default();
    let mut nearest = (heuristic(start_node, goal_node), start_node);

    cost_to.insert(start_node, 0u32);
    queue.push(Reverse((nearest.0, start_node)));

    let mut reached = false;
    while let Some(Reverse((_, node))) = queue.pop() {
        if node == goal_node {
            reached = true;
            break;
        }
        if !done.insert(node) {
            continue;
        }
        if done.len() > MAX_EXPANDED {
            break;
        }

        let remaining = heuristic(node, goal_node);
        if remaining < nearest.0 {
            nearest = (remaining, node);
        }

        let cost = cost_to[&node];
        for (dx, dy) in NEIGHBOURS {
            let next = (node.0 + dx, node.1 + dy);
            if done.contains(&next) {
                continue;
            }
            let Some(factor) = node_at(next).cost_factor() else {
                continue;
            };

            let diagonal = dx != 0 && dy != 0;
            // No cutting a corner: both nodes beside a diagonal step must be passable.
            if diagonal
                && (node_at((node.0 + dx, node.1)) == Node::Closed
                    || node_at((node.0, node.1 + dy)) == Node::Closed)
            {
                continue;
            }

            let step = if diagonal { DIAGONAL_COST } else { STEP_COST };
            let next_cost = cost + step * factor;
            if cost_to.get(&next).is_none_or(|&old| next_cost < old) {
                cost_to.insert(next, next_cost);
                came_from.insert(next, node);
                queue.push(Reverse((next_cost + heuristic(next, goal_node), next)));
            }
        }
    }

    let end = if reached { goal_node } else { nearest.1 };
    if end == start_node {
        return Vec::new();
    }

    let mut nodes = vec![end];
    while let Some(&previous) = came_from.get(nodes.last().unwrap()) {
        if previous == start_node {
            break;
        }
        nodes.push(previous);
    }
    nodes.reverse();

    let mut waypoints = simplify(start_node, &nodes);
    if reached {
        // The last node is the goal: aim at the goal itself, not at the centre of its node.
        *waypoints.last_mut().unwrap() = goal;
    }
    waypoints.truncate(MAX_WAYPOINTS);
    waypoints
}

/// Keep only the nodes where the path turns, and the last one, as world pixel positions.
fn simplify(start: (i32, i32), nodes: &[(i32, i32)]) -> Vec<(i32, i32)> {
    let mut waypoints = Vec::new();
    let mut previous = start;
    for (i, &node) in nodes.iter().enumerate() {
        let direction = (node.0 - previous.0, node.1 - previous.1);
        let turns_after = nodes
            .get(i + 1)
            .is_some_and(|next| (next.0 - node.0, next.1 - node.1) != direction);
        if turns_after || i + 1 == nodes.len() {
            waypoints.push(node_center(node));
        }
        previous = node;
    }
    waypoints
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::net::world::world_model::{
        chunk::{CompactPixel, Pixel},
        encoding::PixelRunner,
    };
    use std::time::Instant;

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
        for y in 0..CHUNK_SIZE as i32 {
            for x in 0..CHUNK_SIZE as i32 {
                let material = world(
                    chunk.0 * CHUNK_SIZE as i32 + x,
                    chunk.1 * CHUNK_SIZE as i32 + y,
                );
                runner.put_pixel(
                    Pixel {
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

    fn path_in(
        world: impl Fn(i32, i32) -> u16,
        start: (i32, i32),
        goal: (i32, i32),
    ) -> Vec<(i32, i32)> {
        find_path(
            start,
            goal,
            |chunk| Some(chunk_of(&world, chunk)),
            &materials(),
        )
    }

    /// Whether the straight line between two waypoints stays out of closed pixels, sampled.
    fn line_is_clear(world: &impl Fn(i32, i32) -> u16, a: (i32, i32), b: (i32, i32)) -> bool {
        let steps = a.0.abs_diff(b.0).max(a.1.abs_diff(b.1)).max(1) as i32;
        (0..=steps).all(|i| {
            let x = a.0 + (b.0 - a.0) * i / steps;
            let y = a.1 + (b.1 - a.1) * i / steps;
            world(x, y) != ROCK
        })
    }

    #[test]
    fn open_air_is_one_straight_waypoint() {
        let path = path_in(|_, _| AIR, (8, 8), (600, 8));
        assert_eq!(path, vec![(600, 8)]);
    }

    #[test]
    fn already_there_is_no_path() {
        let path = path_in(|_, _| AIR, (3, 3), (10, 12));
        assert!(path.is_empty());
    }

    #[test]
    fn goes_through_the_gap_in_a_wall() {
        // A wall at x 200..232, open only for y 400..448.
        let world = |x: i32, y: i32| {
            if (200..232).contains(&x) && !(400..448).contains(&y) {
                ROCK
            } else {
                AIR
            }
        };
        let path = path_in(world, (100, 100), (400, 100));
        assert_eq!(*path.last().unwrap(), (400, 100));
        assert!(
            path.iter()
                .any(|&(x, y)| (184..248).contains(&x) && (384..464).contains(&y)),
            "path does not use the gap: {path:?}"
        );
        let mut previous = (100, 100);
        for &waypoint in &path {
            assert!(
                line_is_clear(&world, previous, waypoint),
                "{previous:?} -> {waypoint:?}"
            );
            previous = waypoint;
        }
    }

    #[test]
    fn does_not_cut_a_corner() {
        // Two rock nodes touching at a corner: (16..32, 16..32) and (32..48, 32..48). The
        // diagonal from node (1, 2) to node (2, 1) would squeeze between them.
        let world = |x: i32, y: i32| {
            let a = (16..32).contains(&x) && (16..32).contains(&y);
            let b = (32..48).contains(&x) && (32..48).contains(&y);
            if a || b { ROCK } else { AIR }
        };
        let path = path_in(world, (24, 40), (40, 24));
        assert_ne!(
            path,
            vec![(40, 24)],
            "went diagonally between the two rocks"
        );
        assert_eq!(*path.last().unwrap(), (40, 24));
    }

    #[test]
    fn a_node_with_a_few_rock_pixels_is_open() {
        // A thin stalactite: one pixel column of rock in every node.
        let world = |x: i32, _: i32| if x.rem_euclid(16) == 5 { ROCK } else { AIR };
        let path = path_in(world, (8, 8), (300, 8));
        assert_eq!(path, vec![(300, 8)]);
    }

    #[test]
    fn prefers_a_dry_route_over_a_short_swim() {
        // Water between the two points, with air above it.
        let world = |_: i32, y: i32| if y >= 64 { WATER } else { AIR };
        let path = path_in(world, (8, 200), (600, 200));
        assert!(
            path.iter().any(|&(_, y)| y < 64),
            "did not leave the water: {path:?}"
        );
    }

    #[test]
    fn walled_in_goes_to_the_nearest_point() {
        // The start is in a closed room; the goal is outside it to the right.
        let world = |x: i32, y: i32| {
            let inside = (32..160).contains(&x) && (32..160).contains(&y);
            let room = (16..176).contains(&x) && (16..176).contains(&y);
            if room && !inside { ROCK } else { AIR }
        };
        let path = path_in(world, (48, 96), (400, 96));
        let &(x, _) = path.last().expect("a partial path");
        assert!(
            (144..160).contains(&x),
            "did not stop at the right wall: {path:?}"
        );
    }

    #[test]
    fn unknown_chunks_can_be_crossed() {
        let path = find_path((8, 8), (1000, 8), |_| None, &materials());
        assert_eq!(*path.last().unwrap(), (1000, 8));
    }

    #[test]
    fn a_long_search_stays_bounded() {
        // A goal far away behind a wall that has no gap: the search gives up at its limit.
        let world = |x: i32, _: i32| if (2000..2032).contains(&x) { ROCK } else { AIR };
        let started = Instant::now();
        let path = path_in(world, (8, 8), (4000, 8));
        assert!(!path.is_empty());
        assert!(path.len() <= MAX_WAYPOINTS);
        // Generous, for debug builds: the point is that it does not run away.
        assert!(
            started.elapsed().as_secs() < 10,
            "took {:?}",
            started.elapsed()
        );
    }
}
