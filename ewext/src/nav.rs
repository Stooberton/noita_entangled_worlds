//! Path plans for the notplayer AI over the engine's own pathfinding grid.
//!
//! The engine keeps, for every loaded world chunk, a grid of 4 px cells with a flags byte each, and
//! refreshes it inside the world update when terrain changes. `EngineGrid` reads those flags and
//! `shared::nav` plans over them. The layout comes from the engine notes (`pathfinding.md`, "Grid
//! internals") and is valid for the Steam build of Aug 12 2024 only.

use std::cell::{Cell as StdCell, RefCell};
use std::time::Instant;

use eyre::OptionExt;
use noita_api::lua::{LuaState, ValuesOnStack};
use shared::nav::{Cell, NavMap, Planner, Terrain, plan_text};

use crate::addr_grabber::grabbed_globals;

/// The world object in the game global, and the pathfinder in the world object.
const GAME_GLOBAL_WORLD: usize = 0x10;
const WORLD_PATHFINDER: usize = 0x544;

/// A pathfinding chunk covers 512 px: 128 x 128 cells.
const CHUNK_CELLS_SHIFT: i32 = 7;
const CHUNK_CELLS_MASK: i32 = 127;
/// The ring holds 256 x 256 chunk pointers and wraps.
const RING_MASK: i32 = 0xff;

/// In a chunk: its origin in world pixels, and the cells.
const CHUNK_ORIGIN_X: usize = 0x4;
const CHUNK_ORIGIN_Y: usize = 0x8;
const CHUNK_CELLS: usize = 0xc;
const CELL_SIZE: usize = 0x20;
const CELL_FLAGS: usize = 0xf;

const FLAG_FIRE: u8 = 0x01;
const FLAG_POISON: u8 = 0x02;
const FLAG_RADIOACTIVE: u8 = 0x04;
const FLAG_LIQUID: u8 = 0x20;
const FLAG_SOLID: u8 = 0x40;

/// The engine's pathfinding grid, for the length of one call from Lua.
struct EngineGrid {
    /// 256 x 256 chunk pointers.
    ring: *const *const u8,
    /// The chunk looked up last: its chunk coordinates and its pointer (null when it has no data).
    last: StdCell<Option<(i32, i32, *const u8)>>,
}

impl EngineGrid {
    /// SAFETY: call on the game's main thread from a Lua callback, after `grab_addrs`. The engine
    /// changes the ring and the flags only inside its world update, which is not running then.
    unsafe fn new() -> Option<Self> {
        unsafe {
            let game_global = *grabbed_globals().game_global as *const u8;
            if game_global.is_null() {
                return None;
            }
            let world = *game_global.add(GAME_GLOBAL_WORLD).cast::<*const u8>();
            if world.is_null() {
                return None;
            }
            let holder = *world.add(WORLD_PATHFINDER).cast::<*const *const u8>();
            if holder.is_null() {
                return None;
            }
            let grid = *holder;
            if grid.is_null() {
                return None;
            }
            let ring = *grid.cast::<*const *const u8>();
            if ring.is_null() {
                return None;
            }
            Some(Self {
                ring,
                last: StdCell::new(None),
            })
        }
    }

    /// The chunk at chunk coordinates, or null when the engine has no data for it.
    fn chunk(&self, chunk_x: i32, chunk_y: i32) -> *const u8 {
        if let Some((x, y, chunk)) = self.last.get()
            && (x, y) == (chunk_x, chunk_y)
        {
            return chunk;
        }
        let slot = (((chunk_y & RING_MASK) << 8) + (chunk_x & RING_MASK)) as usize;
        // SAFETY: the ring has 256 x 256 slots, and a chunk in it is alive; see `new`.
        let chunk = unsafe {
            let chunk = *self.ring.add(slot);
            // The ring wraps, so the slot can hold a chunk from 256 chunks away.
            let here = !chunk.is_null()
                && *chunk.add(CHUNK_ORIGIN_X).cast::<i32>() == chunk_x << 9
                && *chunk.add(CHUNK_ORIGIN_Y).cast::<i32>() == chunk_y << 9;
            if here { chunk } else { std::ptr::null() }
        };
        self.last.set(Some((chunk_x, chunk_y, chunk)));
        chunk
    }
}

fn cell_of(flags: u8) -> Cell {
    if flags & FLAG_SOLID != 0 {
        Cell::Solid
    } else if flags & (FLAG_FIRE | FLAG_POISON | FLAG_RADIOACTIVE) != 0 {
        Cell::Harmful
    } else if flags & FLAG_LIQUID != 0 {
        Cell::Liquid
    } else {
        Cell::Open
    }
}

impl Terrain for EngineGrid {
    fn cell(&self, cx: i32, cy: i32) -> Cell {
        let chunk = self.chunk(cx >> CHUNK_CELLS_SHIFT, cy >> CHUNK_CELLS_SHIFT);
        if chunk.is_null() {
            return Cell::Unknown;
        }
        let index = ((cy & CHUNK_CELLS_MASK) * 128 + (cx & CHUNK_CELLS_MASK)) as usize;
        // SAFETY: the index is inside the 128 x 128 cells of a live chunk.
        cell_of(unsafe { *chunk.add(CHUNK_CELLS + index * CELL_SIZE + CELL_FLAGS) })
    }

    /// Each row of the rectangle is read in pieces, one for each chunk it crosses, with one chunk
    /// look-up for each piece.
    fn read_rect(&self, cx: i32, cy: i32, width: usize, height: usize, out: &mut [Cell]) {
        const CHUNK_SIDE: usize = 1 << CHUNK_CELLS_SHIFT;
        for row in 0..height {
            let y = cy + row as i32;
            let mut column = 0;
            while column < width {
                let x = cx + column as i32;
                let in_chunk = (x & CHUNK_CELLS_MASK) as usize;
                let piece = (CHUNK_SIDE - in_chunk).min(width - column);
                let target = &mut out[row * width + column..row * width + column + piece];
                let chunk = self.chunk(x >> CHUNK_CELLS_SHIFT, y >> CHUNK_CELLS_SHIFT);
                if chunk.is_null() {
                    target.fill(Cell::Unknown);
                } else {
                    let first = (y & CHUNK_CELLS_MASK) as usize * CHUNK_SIDE + in_chunk;
                    // SAFETY: the piece stays inside one row of the 128 x 128 cells of a live
                    // chunk.
                    let flags = unsafe { chunk.add(CHUNK_CELLS + first * CELL_SIZE + CELL_FLAGS) };
                    for (i, cell) in target.iter_mut().enumerate() {
                        *cell = cell_of(unsafe { *flags.add(i * CELL_SIZE) });
                    }
                }
                column += piece;
            }
        }
    }
}

thread_local! {
    /// What the planner learned of the world, kept from call to call on the game's main thread.
    /// The map checks its tiles against the grid in each plan, so a terrain change or a new run
    /// is seen.
    static MAP: RefCell<NavMap> = RefCell::new(NavMap::for_player());
}

/// A map larger than this many tiles (up to about 25 KB each) is started again.
const MAX_MAP_TILES: usize = 3000;

/// Plan a path. Args: start x, y, goal x, y (world pixels), the flight time left, and whether to
/// add what the planner looked at. Plans are for the default tank, `shared::nav::PLAYER_TANK`.
/// Returns the plan as text; see `shared::nav::plan_text` and `Planner::debug_text`.
pub(crate) fn nav_plan(lua: LuaState) -> eyre::Result<ValuesOnStack> {
    let called = Instant::now();
    let start = (lua.to_number(1) as f32, lua.to_number(2) as f32);
    let goal = (lua.to_number(3) as f32, lua.to_number(4) as f32);
    let fuel = lua.to_number(5) as f32;
    let debug = lua.to_bool(6);

    // SAFETY: Lua calls this on the main thread, outside the world update.
    let grid = unsafe { EngineGrid::new() }.ok_or_eyre("The pathfinding grid is not there")?;
    let grid_time = called.elapsed();
    let out = MAP.with_borrow_mut(|map| {
        if map.size().0 > MAX_MAP_TILES {
            *map = NavMap::for_player();
        }
        let mut planner = Planner::new(&grid, map);
        if debug {
            planner.record_squares();
        }
        let plan = planner.plan(start, goal, fuel);
        let mut out = plan_text(&plan, grid_time, called.elapsed());
        if debug {
            out.push_str(&planner.debug_text());
        }
        out
    });

    lua.push_string(&out);
    Ok(ValuesOnStack(1))
}
