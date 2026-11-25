use super::{omni::OmniPeerId, world::WorldNetMessage};
use crate::net::world::world_model::{ChunkCoord, ChunkData};
use crate::{GameSettings, player_cosmetics::PlayerPngDesc};
use bitcode::{Decode, Encode};
use rustc_hash::FxHashMap;

pub(crate) type Destination = shared::Destination<OmniPeerId>;

pub(crate) struct MessageRequest<T> {
    pub(crate) reliability: tangled::Reliability,
    pub(crate) dst: Destination,
    pub(crate) msg: T,
}

#[derive(Debug, Decode, Encode, Clone)]
pub(crate) enum NetMsg {
    Welcome,
    RequestMods,
    Mods {
        mods: Vec<String>,
    },
    EndRun,
    Kick,
    PeerDisconnected {
        id: OmniPeerId,
    },
    StartGame {
        settings: GameSettings,
        init: bool,
    },
    ModRaw {
        data: Vec<u8>,
    },
    ModCompressed {
        data: Vec<u8>,
    },
    WorldMessage(WorldNetMessage),
    PlayerColor(PlayerPngDesc, bool, Option<OmniPeerId>, String),
    RemoteMsg(shared::RemoteMessage),
    ForwardDesToProxy(shared::des::DesToProxy),
    ForwardProxyToDes(shared::des::ProxyToDes),
    NoitaDisconnected,
    Flags(String),
    RespondFlagNormal(String, bool),
    RespondFlagSlow(usize, bool),
    RespondFlagMoon(i32, i32, bool),
    PlayerPosition(i32, i32, bool, bool),
    RespondFlagStevari(i32, i32, OmniPeerId),
    AudioData(Vec<Vec<u8>>, bool, i32, i32, f32),
    MapData(FxHashMap<ChunkCoord, ChunkData>),
    MatData(FxHashMap<u16, u32>),
    /// One piece of a message that is too large for a single send, see `net::fragment`. `data` is
    /// a piece of that message's wire bytes; `id` ties the pieces of one message together.
    Fragment {
        id: u64,
        index: u32,
        total: u32,
        data: Vec<u8>,
    },
    /// A notplayer's game asks the host for a path from `start` to `goal`, in world pixels. The
    /// host answers the sender with `PathResult` and the same `id`.
    PathRequest {
        id: u32,
        start: (i32, i32),
        goal: (i32, i32),
    },
    /// Waypoints in world pixels for the `PathRequest` with this `id`; empty when there is none.
    PathResult {
        id: u32,
        waypoints: Vec<(i32, i32)>,
    },
}

impl From<MessageRequest<WorldNetMessage>> for MessageRequest<NetMsg> {
    fn from(value: MessageRequest<WorldNetMessage>) -> Self {
        Self {
            msg: NetMsg::WorldMessage(value.msg),
            reliability: value.reliability,
            dst: value.dst,
        }
    }
}
