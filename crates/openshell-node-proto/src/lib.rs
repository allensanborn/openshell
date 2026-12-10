// SPDX-License-Identifier: Apache-2.0

//! Node control protocol (`openshell.node.v1`) and mTLS transport.

#[allow(clippy::all, clippy::pedantic, clippy::nursery, unused_qualifications)]
pub mod node {
    pub mod v1 {
        tonic::include_proto!("openshell.node.v1");
    }
}

pub use node::v1::*;

pub mod tls_reload;
pub mod transport;
