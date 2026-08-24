# KWatcher Event File Format Specification (KWEV)

**Version:** 1.0  
**Status:** Draft  
**Last Updated:** 2026-08-24

---

## 1. Overview

### 1.1 Purpose

The KWEV file format provides a reliable, chunk-based binary format for persisting event streams to disk. It is designed for the KWatcher framework with the following use cases:

- **Durable event queuing**: Events written to disk as they are generated
- **Outage buffering**: Temporary storage when downstream services (e.g., AMQP broker) are unavailable
- **Crash recovery**: In-memory buffers that can be flushed to disk during abnormal termination
- **Dead-letter queue**: Persistent retry mechanism for failed events (Tomb channel)
- **System observability**: Complete event trace for forensics and analysis
- **Testing**: Event playback for integration and regression tests

### 1.2 Design Goals

- **Reliability**: Corruption detection via CRC-32C checksums on all chunks
- **Durability**: Support for mmap-based writes with explicit synchronization points
- **Performance**: Deferred CRC calculation with "NONE" marker for hot-path writes
- **Extensibility**: Chunk-based architecture allows format evolution
- **Efficiency**: Type definitions can be shared across files via linking
- **Compression**: Dictionary-based compression for archived data
- **Encryption**: Encryption at rest with centralized key management
- **Simplicity**: Sequential read/write access pattern

### 1.3 Conventions

Unless otherwise specified:

- All multi-byte integers are encoded in **MSB (Most Significant Byte first / Big Endian)**
- Chunk names are exactly 4 ASCII bytes
- String lengths do not include null terminators
- Strings are UTF-8 encoded

---

## 2. File Structure

### 2.1 Overall Layout

```
┌─────────────────────────┐
│ Magic Bytes (4 bytes)   │  0x4B 0x57 0x45 0x56 ("KWEV")
├─────────────────────────┤
│ HDRA Chunk              │  Header with metadata
├─────────────────────────┤
│ Definition Chunks       │  DRVS, ETYP, ROPH, LINK, HDRB, CRPT, DICT
├─────────────────────────┤
│ Event Chunks (repeated) │  EVNT, EMTA, EDAT, ECPT, EVNC
├─────────────────────────┤
│ Terminal Chunk          │  EOF! or SEVT (mutually exclusive)
└─────────────────────────┘
```

**Terminal Chunks:**

A file MUST end with exactly one terminal chunk type:

- **EOF!**: Standard end-of-file marker with file size validation
- **SEVT**: Streamed event chunk for rolling recorders (self-terminating)

### 2.2 Magic Bytes

Every KWEV file begins with the 4-byte sequence:

```
0x4B 0x57 0x45 0x56
```

Which corresponds to the ASCII string `"KWEV"`.

---

## 3. Chunk Format

### 3.1 Structure

All chunks follow this structure:

```
┌──────────────┬──────────────┬──────────────┬──────────────┐
│ Name         │ Size         │ Contents     │ CRC32        │
│ (4 bytes)    │ (u64)        │ (Size bytes) │ (u32)        │
└──────────────┴──────────────┴──────────────┴──────────────┘
```

**Fields:**

| Field    | Size       | Description                                    |
|----------|------------|------------------------------------------------|
| Name     | 4 bytes    | ASCII identifier (e.g., `"HDRA"`, `"EVNT"`)    |
| Size     | u64        | Content length in bytes                        |
| Contents | Size bytes | Chunk-specific data                            |
| CRC32    | u32        | Checksum over Name + Size + Contents           |

### 3.2 CRC-32C Calculation

The checksum algorithm used is **CRC-32C (Castagnoli)**.

- **Polynomial:** `0x1EDC6F41`
- **Initial Value:** `0xFFFFFFFF`
- **Final XOR:** `0xFFFFFFFF`

This variant is chosen for its hardware acceleration support on modern CPUs (SSE4.2/ARMv8).

### 3.3 CRC Field Values

| Value          | Meaning                                                      |
|----------------|--------------------------------------------------------------|
| Real CRC       | Chunk has been finalized and validated                       |
| `"NONE"`       | Chunk written but CRC not yet calculated (hot-path optimization) |
| `0xAAAAAAAA`   | Sentinel value for intentionally invalid CRC (EOF chunk)    |

Readers MUST validate the CRC32 for each chunk unless it is `"NONE"`. Invalid checksums indicate corruption and SHOULD halt processing of THAT chunk. If the corrupt chunk is an EVNT chunk, a reader MAY proceed with processing the file.

---

## 4. Chunk Types

### 4.1 HDRA - Header A (Required)

Every fully-resolved parsing context MUST contain exactly one HDRA chunk. It contains file and client metadata. When present directly in a file, it MUST be the first chunk after the magic bytes; alternatively it MAY be provided through a LINK chunk resolved before any event chunks.

**On-disk format:**

| Field                  | Type    | Description                                                   |
|------------------------|---------|---------------------------------------------------------------|
| Version                | u16     | Specification version this file implements                    |
| Minimum Version        | u16     | Minimum spec version required for complete reproduction       |
| Configured By          | 4 bytes | Chunk providing additional configuration (default: `"HDRA"`)  |
| Client Name Size (N)   | u16     | Length of the client name string                              |
| Client Name            | N bytes | Name of the client that produced this file                    |
| Client Version         | u16     | Version of the client software                                |
| Minimum Client Version | u16     | Minimum client version for full support                       |

**Notes:**

- If `Configured By` is `"HDRA"`, no additional configuration chunks are needed
- Client name matching is recommended but not required if clients are compatible

**Version semantics:**

| Version | Meaning                                                                          |
|---------|----------------------------------------------------------------------------------|
| 1       | Event properties carry the correlation id in its hex-64 textual wire form (§5.7) |

**Structure (Zig):**

```zig
const HDRA = struct {
    version: u16,
    minimum_version: u16,
    configured_by: [4]u8,
    client_name: []const u8,
    client_version: u16,
    minimum_client_version: u16,
};
```

---

### 4.2 HDRB - Header B (Optional)

Provides chunk name remapping for format evolution or customization. Referenced by `HDRA.Configured By`.

**On-disk format:**

| Field       | Type    | Description              |
|-------------|---------|--------------------------|
| Entry Count | u16     | Number of mappings       |
| Entries     | Entry[] | Array of mapping entries |

**Entry format:**

| Field    | Type    | Description           |
|----------|---------|-----------------------|
| Original | 4 bytes | Original chunk name   |
| New      | 4 bytes | Replacement chunk name|

**Example:**

To specify that `DRVS` should be interpreted as `DRV2`:

```
HDRB: 0x00 0x01 "DRVS" "DRV2"
       └─ count=1
```

**Structure (Zig):**

```zig
const HDRB = struct {
    entries: []Entry,
    
    const Entry = struct {
        original: [4]u8,
        new: [4]u8,
    };
};
```

---

### 4.3 DRVS - Drivers (Required for events)

Defines the event drivers (sources) used in this file. Each driver has a unique ID used by events and type mappings.

**On-disk format:**

| Field        | Type     | Description             |
|--------------|----------|-------------------------|
| Driver Count | u16      | Number of drivers       |
| Drivers      | Driver[] | Array of driver entries |

**Driver entry:**

| Field     | Type      | Description        |
|-----------|-----------|--------------------|
| Name Len  | u16       | Length of name     |
| Type Len  | u16       | Length of type     |
| Name      | name_len  | Driver name string |
| Type      | type_len  | Driver type string |
| Driver ID | u16       | Unique identifier  |

Driver IDs MUST equal the 0-based position of their entry within the chunk. Readers MAY resolve drivers positionally.

**Structure (Zig):**

```zig
const DRVS = struct {
    drivers: []Driver,
    
    const Driver = struct {
        name: []const u8,   // e.g., "kwatcher-window"
        type: []const u8,   // e.g., "window_tracker"
        driver_id: u16,
    };
};
```

---

### 4.4 ETYP - Event Type Mapping (Required for events)

Maps event IDs to human-readable identifiers for a specific driver. There SHOULD be one ETYP chunk per driver defined in DRVS.

**On-disk format:**

| Field         | Type      | Description                      |
|---------------|-----------|----------------------------------|
| Driver ID     | u16       | References DRVS.Driver.driver_id |
| Mapping Count | u16       | Number of mappings               |
| Mappings      | Mapping[] | Array of type mappings           |

**Mapping entry:**

| Field          | Type      | Description            |
|----------------|-----------|------------------------|
| Value          | u16       | Event type ID          |
| Identifier Len | u16       | Length of identifier   |
| Identifier     | len bytes | Event type name string |

**Important:** Event IDs are globally unique across all drivers. Coordination is required to avoid collisions.

**Structure (Zig):**

```zig
const ETYP = struct {
    driver_id: u16,
    mappings: []Mapping,
    
    const Mapping = struct {
        value: u16,
        identifier: []const u8,
    };
};
```

---

### 4.5 ROPH - Route Operation Hashes (Optional)

Maps operation-id hashes (as used in correlation IDs, see Section 5) back to route identifiers for a specific driver. There SHOULD be one ROPH chunk per driver that exposes routes.

**On-disk format:**

| Field         | Type      | Description                      |
|---------------|-----------|----------------------------------|
| Driver ID     | u16       | References DRVS.Driver.driver_id |
| Mapping Count | u16       | Number of mappings               |
| Mappings      | Mapping[] | Array of hash mappings           |

**Mapping entry:**

| Field          | Type      | Description             |
|----------------|-----------|-------------------------|
| Hash           | u32       | FNV-1a-32 operation hash|
| Identifier Len | u16       | Length of identifier    |
| Identifier     | len bytes | Route identifier string |

The hash is the FNV-1a-32 digest of the string:

```
{client}:{driver}:{route}
```

where `{client}` is the HDRA client name, `{driver}` the driver name, and `{route}` the route identifier. The stored identifier is the bare route id; the chunk is already scoped to a driver.

**Structure (Zig):**

```zig
const ROPH = struct {
    driver_id: u16,
    mappings: []Mapping,

    const Mapping = struct {
        hash: u32,
        identifier: []const u8,
    };
};
```

---

### 4.6 LINK - External Reference (Optional)

Loads chunk definitions from another location, enabling shared type definitions across multiple event files.

**On-disk format:**

| Field     | Type   | Description              |
|-----------|--------|--------------------------|
| Link Type | u8     | Type discriminator (0-3) |
| Payload   | varies | Type-specific data       |

**Link types:**

| Value | Name | Description                    |
|-------|------|--------------------------------|
| 0     | REL  | Path relative to current file  |
| 1     | ABS  | Absolute filesystem path       |
| 2     | HTTP | Remote URL                     |
| 3     | JUMP | Offset within current file     |

**Payload formats:**

**REL (0), ABS (1), HTTP (2):**

| Field    | Type      | Description     |
|----------|-----------|-----------------|
| Path Len | u16       | Length of path  |
| Path     | len bytes | Path string     |

**JUMP (3):**

| Field      | Type    | Description          |
|------------|---------|----------------------|
| Offset     | u64     | Byte offset in file  |
| Chunk Name | 4 bytes | Target chunk name    |

**Behavior:**

When a parser encounters a LINK chunk, it MUST immediately resolve the target resource and load any definitions (such as HDRA, DRVS, ETYP, ROPH, or DICT) found therein into the current parsing context before processing any subsequent event chunks. Event chunks in a linked file do not contribute to the linking file's event stream.

REL paths are resolved relative to the directory of the file containing the LINK chunk.

**Structure (Zig):**

```zig
const LinkType = enum(u8) {
    rel = 0,
    abs = 1,
    http = 2,
    jump = 3,
};

const LINK = union(LinkType) {
    rel: []const u8,
    abs: []const u8,
    http: []const u8,
    jump: struct {
        offset: u64,
        name: [4]u8,
    },
};
```

---

### 4.7 EVNT - Events (Data)

Contains one or more serialized events with both data and properties. Multiple EVNT chunks MAY appear in a file.

**On-disk format:**

| Field       | Type    | Description      |
|-------------|---------|------------------|
| Event Count | u16     | Number of events |
| Events      | Event[] | Array of events  |

**Event entry:**

| Field          | Type      | Description                  |
|----------------|-----------|------------------------------|
| Event ID       | u16       | Global event type identifier |
| Data Len       | u16       | Length of event data         |
| Properties Len | u16       | Length of properties         |
| Data           | data_len  | Event-specific payload       |
| Properties     | prop_len  | Framework metadata           |

**Data vs Properties:**

- **Data**: User-defined event payload (e.g., window title, Spotify track)
- **Properties**: Framework metadata (correlation IDs, retry counts, timestamps, routing keys)

**Encoding:**

This specification does not enforce the contents of Data or Properties, with one exception: Properties MUST carry the event's correlation id, encoded in its 64-character hex wire form (§5.7).

The reference encoding is:

- **Data**: the event payload as compact ZON (no whitespace, defaulted optional fields omitted). A driver MAY define its own binary encoding for its event payloads.
- **Properties**: a compact ZON struct with the canonical forms:

```
.{.correlation_id="<64 hex>"}
.{.attempts=N,.correlation_id="<64 hex>"}
```

  `attempts` MUST be omitted when 0.

**Limits:**

All counts and lengths in event chunks are u16: the event count, per-event data and properties lengths, driver and mapping counts, and the client name length. Writers MUST split events across multiple chunks rather than overflow a count, and MUST NOT emit events whose data or properties exceed 65535 bytes.

**Structure (Zig):**

```zig
const EVNT = struct {
    events: []Event,
    
    const Event = struct {
        event_id: u16,
        data: []const u8,
        properties: []const u8,
    };
};
```

---

### 4.8 EMTA - Event Metadata (Optional)

Contains event metadata (properties) only, without data payloads. Used for production deployments where payloads contain PII and should not be stored.

**On-disk format:**

| Field       | Type            | Description              |
|-------------|-----------------|--------------------------|
| Event Count | u16             | Number of events         |
| Events      | MetadataEvent[] | Array of metadata events |

**MetadataEvent entry:**

| Field          | Type      | Description                  |
|----------------|-----------|------------------------------|
| Event ID       | u16       | Global event type identifier |
| Properties Len | u16       | Length of properties         |
| Properties     | prop_len  | Framework metadata           |

**Usage:** EMTA chunks can be paired with EDAT or ECPT chunks for optional payload storage.

**Structure (Zig):**

```zig
const EMTA = struct {
    events: []MetadataEvent,
    
    const MetadataEvent = struct {
        event_id: u16,
        properties: []const u8,
    };
};
```

---

### 4.9 EDAT - Event Data (Optional)

Contains event data payloads only, paired with a preceding EMTA chunk. The nth payload corresponds to the nth event in the paired EMTA.

**On-disk format:**

| Field         | Type      | Description        |
|---------------|-----------|--------------------|
| Payload Count | u16       | Number of payloads |
| Payloads      | Payload[] | Array of payloads  |

**Payload entry:**

| Field    | Type     | Description       |
|----------|----------|-------------------|
| Data Len | u16      | Length of data    |
| Data     | data_len | Event payload     |

**Structure (Zig):**

```zig
const EDAT = struct {
    payloads: []Payload,
    
    const Payload = struct {
        data: []const u8,
    };
};
```

---

### 4.10 ECPT - Encrypted Payloads (Optional)

Contains encrypted event data, paired with a preceding EMTA chunk. The entire payload blob is encrypted.

**On-disk format:**

| Field              | Type      | Description                      |
|--------------------|-----------|----------------------------------|
| Key ID             | 16 bytes  | UUID of encryption key           |
| Nonce              | 12 bytes  | Unique nonce for this chunk      |
| Encrypted Data Len | u64       | Length of ciphertext             |
| Encrypted Data     | len bytes | Encrypted EDAT chunk             |
| Auth Tag           | 16 bytes  | AEAD authentication tag          |

**Behavior:**

When decrypted, the Encrypted Data field contains a valid EDAT chunk structure.

**Structure (Zig):**

```zig
const ECPT = struct {
    key_id: [16]u8,
    nonce: [12]u8,
    encrypted_data: []const u8,
    auth_tag: [16]u8,
};
```

---

### 4.11 CRPT - Cryptography Metadata (Optional)

Defines encryption keys used by ECPT chunks. Typically loaded via LINK from a centralized secret store.

**On-disk format:**

| Field     | Type     | Description              |
|-----------|----------|--------------------------|
| Key ID    | 16 bytes | UUID of this key         |
| Algorithm | u8       | Encryption algorithm     |

**Algorithm values:**

| Value | Algorithm           |
|-------|---------------------|
| 0     | AES-256-GCM         |
| 1     | ChaCha20-Poly1305   |

**Structure (Zig):**

```zig
const CRPT = struct {
    key_id: [16]u8,
    algorithm: Algorithm,
    
    const Algorithm = enum(u8) {
        aes256_gcm = 0,
        chacha20_poly1305 = 1,
    };
};
```

---

### 4.12 DICT - Compression Dictionary (Optional)

Contains a pre-trained compression dictionary for efficient compression of event data.

**On-disk format:**

| Field              | Type       | Description                  |
|--------------------|------------|------------------------------|
| Dictionary ID      | u16        | Id of the dictionary         |
| Dictionary Version | u16        | Version for tracking updates |
| Algorithm          | u8         | Compression algorithm ID     |
| Dictionary Size    | u32        | Size of dictionary data      |
| Dictionary Data    | size bytes | The trained dictionary       |

**Algorithm values:**

| Value | Algorithm |
|-------|-----------|
| 0     | zstd      |
| 1     | lz4       |

Dictionary id 0 and dictionary version 0 are reserved (see EVNC); DICT chunks MUST NOT be minted with either.

**Structure (Zig):**

```zig
const DICT = struct {
    id: u16,
    version: u16,
    algorithm: u8,
    dictionary: []const u8,
};
```

---

### 4.13 EVNC - Compressed Events (Optional)

Contains compressed event chunks for archival storage.

**On-disk format:**

| Field              | Type      | Description                                               |
|--------------------|-----------|-----------------------------------------------------------|
| Compression Type   | u8        | Algorithm identifier                                      |
| Dictionary Id      | u16       | Which DICT to use (0 = none, ignored if not lz4 and zstd) |
| Dictionary Version | u16       | Which version of the DICT to use (0 = latest available)   |
| Uncompressed Size  | u64       | For decompression buffer                                  |
| Compressed Data    | remaining | Compressed chunk data                                     |

The fixed envelope preceding the compressed data is exactly 13 bytes. The compressed data carries no inner length field; it runs to the end of the chunk.

**Compression types:**

| Value | Algorithm |
|-------|-----------|
| 0     | none      |
| 1     | zstd      |
| 2     | xz        |
| 3     | lz4       |

The compressed data, when decompressed, contains one or more valid EVNT, EMTA, or EDAT chunks.

**Structure (Zig):**

```zig
const EVNC = struct {
    compression: CompressionType,
    dictionary_id: u16,
    dictionary_version: u16,
    uncompressed_size: u64,
    compressed_data: []const u8,
    
    const CompressionType = enum(u8) {
        none = 0,
        zstd = 1,
        xz = 2,
        lz4 = 3,
    };
};
```

---

### 4.14 EOF! - End of File

Signals the end of valid data in the file. Contains the expected file size for integrity validation.

**On-disk format:**

```
┌──────────────┬──────────────┬──────────────┐
│ "EOF!"       │ file_size    │ 0xAAAAAAAA   │
│ (4 bytes)    │ (u64)        │ (u32)        │
└──────────────┴──────────────┴──────────────┘
```

**Fields:**

| Field     | Type | Description                                             |
|-----------|------|---------------------------------------------------------|
| Name      | 4B   | `"EOF!"` (0x454F4621)                                   |
| Size      | u64  | Total file size in bytes, including the EOF! chunk itself |
| CRC       | u32  | Always `0xAAAAAAAA` (sentinel value)                    |

**Behavior:**

- Readers MUST stop processing after successfully reading an EOF! chunk
- Readers MUST verify that the stored size matches the offset reached after reading the EOF! chunk
- Absence of EOF! indicates incomplete or corrupted file
- Writers MUST add EOF! atomically during clean shutdown or via panic handler
- The `0xAAAAAAAA` CRC follows Zig's convention of using 0xAA for invalid/uninitialized bytes

---

### 4.15 SEVT - Streamed Event (Terminal)

The streamed event chunk is a special case chunk used by rolling recorders. It is a terminal chunk like EOF!, so they are mutually exclusive. There can be no chunks except more SEVT chunks after a SEVT chunk.

The SEVT chunk diverges in shape from the existing chunk framing.

**On-disk format:**

```
┌──────────────┬─────────────┬───────────────────────────────────┬────────────────┐
│ Name         │ Random Salt │ Contents                          │ End Marker     │
│ (4 bytes)    │ (32 bytes)  │ (Until end marker is reached)     │ (44 bytes)     │
└──────────────┴─────────────┴───────────────────────────────────┴────────────────┘
```

**Header fields:**

| Field       | Size     | Description                                       |
|-------------|----------|---------------------------------------------------|
| Name        | 4 bytes  | `"SEVT"` (0x53455654)                             |
| Random Salt | 32 bytes | Freshly generated random bytes, unique per chunk  |

The salt MUST be freshly generated random bytes, unique per chunk. An all-zero salt is invalid; readers MUST reject it.

#### 4.15.1 End Marker

The end marker has the following shape:

```
┌──────────────┬─────────────────────────────┬───────────────────────┬──────────────────────────┐
│ Zeroes       │ Random Salt (matches header)│ Name (matches header) │ CRC                      │
│ (u32 = 0)    │ (32 bytes)                  │ (4 bytes)             │ (u32)                    │
└──────────────┴─────────────────────────────┴───────────────────────┴──────────────────────────┘
```

| Field  | Size     | Description                                                 |
|--------|----------|-------------------------------------------------------------|
| Zeroes | u32      | Always 0x00000000                                           |
| Salt   | 32 bytes | Must match the salt in the chunk header                     |
| Name   | 4 bytes  | Must match the chunk name (`"SEVT"`)                        |
| CRC    | u32      | CRC-32C over the preceding 40 bytes (zeroes + salt + name)  |

#### 4.15.2 Record Format

The contents consist of one or more records:

```
┌──────────────┬──────────────┬──────────────┐
│ Size         │ Event Body   │ CRC          │
│ (u32)        │ (Size bytes) │ (u32)        │
└──────────────┴──────────────┴──────────────┘
```

| Field      | Size       | Description                                    |
|------------|------------|------------------------------------------------|
| Size       | u32        | Length of event body in bytes                  |
| Event Body | Size bytes | Event data                                     |
| CRC        | u32        | CRC-32C over: salt (32B) \|\| size (4B) \|\| body |

The event body is byte-identical to a single EVNT event entry (§4.7):

```
u16 event_id ; u16 data_len ; u16 properties_len ; data ; properties
```

A record's size is therefore `6 + data_len + properties_len`.

A record size of 0 is invalid. Readers encountering a size of 0 MUST parse the following bytes as an end marker. A record size that exceeds the number of bytes remaining in the file is invalid and indicates a torn chunk.

The record CRC is a CRC-32C computed over the concatenation of:

```
salt (32 bytes) || size (4 bytes) || body (size bytes)
```

The salt is prepended to the checksummed bytes rather than stored; this ensures records from any other chunk instance (e.g., stale data from a previous file generation) fail validation.

#### 4.15.3 Recovery Procedure

A reader walks the contents record by record:

1. Read the next u32 at the current offset.
2. If it is 0, validate the following 40 bytes as an end marker: the salt and name MUST match the chunk header and the marker CRC MUST verify. If valid, the chunk is sealed and ends here. If invalid, the chunk is torn.
3. Otherwise treat it as a record size. If the size exceeds the remaining file length, or the record CRC fails to verify, the chunk is torn.
4. If the record verifies, advance past it and repeat.

**Torn chunk handling:**

A torn chunk MUST be truncated at the end of the last valid record (or at the start of the contents if no record is valid). All bytes at and beyond the truncation point are untrusted.

A reader MAY choose to continue reading after an end marker closes a chunk with a corrupt record.

A reader MAY choose to attempt to recover subsequent chunks after a malformed SEVT chunk by scanning for a valid chunk start that is paired with a valid end marker.

#### 4.15.4 Skipping Sealed SEVT Chunks

SEVT chunks carry no size field. A reader skipping a sealed SEVT chunk MUST walk its record chain to the end marker as described in the recovery procedure. Readers MUST NOT locate markers by pattern scanning.

#### 4.15.5 Writer Discipline (Informative)

The intended write pattern, inherited from the EOF! chunk it replaces: after appending each record, the writer re-writes the end marker immediately after it, so that a quiescent file always ends in a valid marker. The next append overwrites that marker with the new record's bytes.

Readers cannot rely on this after a crash — the recovery procedure above handles all resulting tail states — but writers SHOULD follow it so that clean shutdown requires no separate sealing step.

---

## 5. Correlation ID

### 5.1 Overview

The Correlation ID is a 32-byte (256-bit) packed structure that uniquely identifies events and enables distributed tracing across services.

### 5.2 Structure

```
┌────────────────────────────────────────────────────────┬────────────────────────────────────┐
│           IMMUTABLE TRACE IDENTITY (22 bytes)          │    MUTABLE HOP IDENTITY (10 bytes) │
├──────────┬─────────┬───────────┬─────────┬─────┬───────┼────────────┬──────────────┬─────────┤
│timestamp │ version │ root_op_id│ user_id │flags│entropy│parent_span │ current_op_id│ span_id │
│  (8B)    │  (1B)   │   (4B)    │  (4B)   │(1B) │ (4B)  │   (3B)     │     (4B)     │  (3B)   │
└──────────┴─────────┴───────────┴─────────┴─────┴───────┴────────────┴──────────────┴─────────┘
```

### 5.3 Field Descriptions

**Immutable Trace Identity (22 bytes):**

| Field       | Size | Description                                      |
|-------------|------|--------------------------------------------------|
| timestamp   | u64  | Nanosecond timestamp of the root event           |
| version     | u8   | Format version (0x01)                            |
| root_op_id  | u32  | Hash of the first operation that started trace   |
| user_id     | u32  | Originating principal (user)                     |
| flags       | u8   | Bitmask (is_synthetic, is_replay, etc.)          |
| entropy     | u32  | Random bytes for collision resistance            |

**Mutable Hop Identity (10 bytes):**

| Field          | Size | Description                              |
|----------------|------|------------------------------------------|
| parent_span_id | u24  | Unique execution ID of the caller        |
| current_op_id  | u32  | Hash of THIS operation                   |
| span_id        | u24  | Unique execution ID of this hop          |

### 5.4 Flags Byte

| Bit | Name         | Description                        |
|-----|--------------|------------------------------------|
| 0   | is_synthetic | Event is from test/mock source     |
| 1   | is_replay    | Event replayed from tomb/archive   |
| 2-7 | reserved     | Reserved for future use            |

### 5.5 Sort Characteristics

The structure is designed for optimal columnar database performance:

1. **timestamp first**: Time-range queries are prefix scans
2. **version second**: Format versions naturally separate
3. **root_op_id third**: Operations group within time ranges
4. **user_id fourth**: Users group within operations
5. **entropy last in immutable**: Pure tie-breaker

This ordering optimizes for common query patterns:

```sql
-- Time range (most common) - prefix scan
WHERE timestamp BETWEEN x AND y

-- Time + operation
WHERE timestamp BETWEEN x AND y AND root_op_id = hash('GET /api/users')

-- Time + operation + user
WHERE timestamp BETWEEN x AND y AND root_op_id = hash('...') AND user_id = 123
```

### 5.6 Effective Entropy

For collision resistance, effective entropy is 23 bytes (184 bits):

- timestamp (8B): Nanosecond precision
- user_id (4B): User scoping
- entropy (4B): Random component
- root_op_id (4B): Operation scoping
- span_id (3B): Per-hop uniqueness

A single user performing the same operation will never generate two events in the same nanosecond, making collisions practically impossible.

### 5.7 Wire Representation

**Structure (Zig):**

```zig
pub const CorrelationID = packed struct(u256) {
    // === IMMUTABLE TRACE IDENTITY (22 Bytes) ===
    timestamp: u64,
    version: u8,
    root_op_id: u32,
    user_id: u32,
    flags: u8,
    entropy: u32,

    // === MUTABLE HOP IDENTITY (10 Bytes) ===
    parent_span_id: u24,
    current_op_id: u32,
    span_id: u24,
};
```

**Binary form:** 32 bytes; fields laid out in declaration order, each encoded big-endian. An all-zero value denotes an unset correlation id.

**Textual form:** the 64 lowercase hexadecimal characters of the binary form. This is the form carried in event properties (§4.7).

**Operation ids:** `root_op_id` and `current_op_id` are FNV-1a-32 hashes of the operation name. For route operations the hashed string is `{client}:{driver}:{route}` — the same digest recorded by ROPH chunks (§4.5).

---

## 6. Two-Channel Recording

### 6.1 Overview

KWEV supports two recording channels for different event lifecycles:

- **Log Channel**: Successful events and general observability
- **Tomb Channel**: Failed events awaiting retry (dead-letter queue)

### 6.2 Log Channel

Records all successfully processed events for observability and analysis.

**Characteristics:**

- High volume
- Larger file sizes (configurable, e.g., 64KB-512KB)
- Rotates by size
- Archived with compression after rotation

**File naming:**

```
{stamp}-thread-{id}.{index}.kwev
1755993600000-thread-140.0.kwev
1755993600000-thread-140.1.kwev
...
```

`{stamp}` is a millisecond epoch timestamp fixed for the lifetime of the producer, `{id}` identifies the writing thread, and `{index}` is the rotation counter.

### 6.3 Tomb Channel

Records failed events for persistent retry with exponential backoff.

**Characteristics:**

- Low volume (only failures)
- Smaller file sizes (configurable, e.g., 16KB-64KB)
- Rotates by size OR time (for timely retries)
- On rotation: events with attempts < threshold are requeued

**Retry logic:**

| Attempt Range | Behavior                              |
|---------------|---------------------------------------|
| 1-3           | Immediate retry (in-memory requeue)   |
| 4-9           | Write to tomb, retry on rotation      |
| 10+           | Dead letter (permanent archive)       |

**File naming:**

```
{stamp}-tomb-{id}.{index}.kwev
1755993600000-tomb-140.0.kwev
1755993600000-tomb-140.1.kwev
...
```

---

## 7. Hot-Path Optimization

### 7.1 Deferred CRC Calculation

To maximize write throughput, CRC calculation is deferred until file rotation.

**Write path (hot):**

1. Write event data
2. Write `"NONE"` as CRC placeholder
3. Write EOF! chunk with file size
4. Flush to disk
5. No CRC calculation overhead

**Finalize path (on rotation):**

1. Calculate real CRC over entire EVNT chunk
2. Overwrite `"NONE"` with real CRC
3. Write final EOF! chunk
4. Truncate file to actual size

### 7.2 Reader Behavior

A reader encountering a CRC field whose bytes spell `"NONE"` MUST treat the chunk as unfinalized: the chunk is read best-effort and no checksum validation is performed. Any other CRC value MUST be validated; a mismatch indicates corruption of that chunk.

### 7.3 Crash Recovery

| File State | Indicators | Recovery Action |
|------------|------------|-----------------|
| Complete, validated | Real CRC, EOF! present | Normal read |
| Complete, unvalidated | "NONE" CRC, EOF! present | Best-effort read |
| Truncated | EOF! size != actual size | Partial recovery |
| Incomplete | No EOF! chunk | Discard or repair |

### 7.4 EOF! vs SEVT

Both are terminal chunks but serve different use cases:

| Aspect | EOF! | SEVT |
|--------|------|------|
| Use case | Batch/buffered writes | Rolling/streaming writes |
| Chunk framing | Standard (size in header) | Custom (record chain) |
| Crash granularity | Entire EVNT chunk | Per-record |
| CRC calculation | Deferred ("NONE" marker) | Per-record |
| Skip without reading | Yes (use size field) | No (must walk records) |
| File size validation | Yes (stored in chunk) | No |
| Recovery complexity | Simple | Walk record chain |

**When to use EOF!:**

- Buffered writes with periodic flush
- Files that are finalized before close
- When skip-without-read is important

**When to use SEVT:**

- Continuous streaming with crash safety
- Per-record durability required
- Rolling recorders that never "close"

---

## 8. Storage Architecture

### 8.1 Storage Tiers

**LIVE (Local):**

```
{stamp}-thread-0.5.kwev (active, uncompressed, "NONE" CRC)
├─ Frequent writes
├─ Small files (64-512KB)
└─ Rotates when full or on shutdown
```

**WARM (Global Event Store):**

```
events-2026-01-13-kwatcher-http-user123.kwev
├─ Compressed (zstd with dictionary)
├─ Encrypted (ECPT)
├─ Indexed (metadata in QuestDB)
└─ User/service siloed
```

**COLD (Archive):**

```
events-2026-01-kwatcher-http-user123.kwev.xz
├─ Maximum compression (xz)
├─ Monthly/yearly aggregation
└─ Rare access (forensics only)
```

### 8.2 File Processing Pipeline

```
1. Service writes to LIVE file
   └─ {stamp}-thread-0.5.kwev (local, fast writes)

2. File rotates at configured size
   └─ {stamp}-thread-0.5.kwev → {stamp}-thread-0.6.kwev

3. Background job (in-process or a separate sidecar service) processes rotated file:
   ├─ Parse KWEV → extract EMTA events
   ├─ Batch insert to QuestDB (index)
   ├─ Re-encrypt payloads if keeping
   ├─ Compress with trained dictionary
   └─ Archive to user/service silo

4. Query QuestDB for analytics
   └─ Fetch payloads from KWEV files when needed
```

### 8.3 Storage Efficiency

**Compression ratios (with trained dictionary):**

| Data Type | Uncompressed | Compressed | Ratio |
|-----------|--------------|------------|-------|
| EMTA (properties only) | 100 bytes/event | ~3 bytes/event | 33:1 |
| EDAT (payloads) | 200 bytes/event | ~10 bytes/event | 20:1 |
| Combined | 300 bytes/event | ~13 bytes/event | 23:1 |

**Annual storage (100M events):**

| Mode | Storage |
|------|---------|
| Uncompressed | ~30 GB |
| Compressed (no dict) | ~5 GB |
| Compressed (dict) | ~1.3 GB |

---

## 9. Database Integration

### 9.1 Recommended Database

**QuestDB** is recommended for the event index due to:

- Columnar storage (optimal for timestamp-first correlation IDs)
- PostgreSQL wire protocol (familiar tooling)
- Excellent compression
- Fast time-range queries
- Simple operations (single process)

### 9.2 Index Schema

```sql
CREATE TABLE event_index (
    timestamp TIMESTAMP,
    correlation_id BINARY(32),
    trace_id BINARY(22),
    event_type SYMBOL,
    service SYMBOL,
    user_id INT,
    duration_ns LONG,
    attempt_count SHORT,
    
    -- Optional payload reference
    payload_file SYMBOL,
    payload_offset LONG,
    payload_expires_at TIMESTAMP
    
) TIMESTAMP(timestamp) PARTITION BY MONTH;
```

### 9.3 Query Patterns

```sql
-- Get entire trace
SELECT * FROM event_index WHERE trace_id = ?;

-- Time range analysis
SELECT service, quantile(duration_ns, 0.99)
FROM event_index
WHERE timestamp > dateadd('h', -24, now())
GROUP BY service;

-- User activity
SELECT * FROM event_index
WHERE user_id = 123
  AND timestamp BETWEEN '2026-01-13' AND '2026-01-14'
ORDER BY timestamp;
```

---

## 10. Usage Patterns

### 10.1 Minimal Event File (Crash Recovery)

```
KWEV magic
HDRA (client info)
LINK → static.kwev (DRVS, ETYP)
EVNT (events, CRC="NONE")
EOF! (file_size, 0xAAAAAAAA)
```

### 10.2 Self-Contained File

```
KWEV magic
HDRA (client info)
DRVS (driver definitions)
ETYP (event type mappings)
EVNT (events)
EOF! (file_size, 0xAAAAAAAA)
```

### 10.3 Production Mode (No Payloads)

```
KWEV magic
HDRA
LINK → definitions.kwev
EMTA (metadata only, no payloads)
EMTA (more metadata)
EOF!
```

### 10.4 Encrypted Payloads

```
KWEV magic
HDRA
LINK → definitions.kwev (includes CRPT)
EMTA (1000 events, plaintext)
ECPT (1000 encrypted payloads)
EOF!
```

### 10.5 Compressed Archive

```
KWEV magic
HDRA
LINK → definitions.kwev (includes DICT)
EVNC (compressed EMTA + EDAT from January)
EOF!
```

### 10.6 Shared Definitions

**static.kwev:**

```
KWEV magic
HDRA
DRVS (all drivers)
ETYP (all type mappings)
ROPH (route operation hashes)
DICT (compression dictionary)
CRPT (encryption key reference)
EOF!
```

**Event files:**

```
KWEV magic
HDRA
LINK → static.kwev
EVNT/EMTA/ECPT (events)
EOF!
```

### 10.7 Rolling Recorder (SEVT)

For continuous streaming with per-record crash safety:

```
KWEV magic
LINK → static.kwev (HDRA, DRVS, ETYP, ROPH)
SEVT:
  ├─ Salt (32 random bytes)
  ├─ Record 1: [size][event body][CRC]
  ├─ Record 2: [size][event body][CRC]
  ├─ Record 3: [size][event body][CRC]
  ├─ ...
  └─ End Marker: [0x00000000][salt][name][CRC]
```

The writer continuously appends records and rewrites the end marker after each. On crash, recovery walks the record chain and truncates at the last valid record.

---

## 11. Future Extensions

### 11.1 Version 2 Candidates

- **EVTT**: Typed events with schema validation
- **INDX**: Random access index within file
- **META**: Extended metadata (tags, descriptions)

### 11.2 Versioning Strategy

New chunk types are backward compatible by design - older readers ignore unknown chunks.

Breaking changes require:

- Increment `HDRA.Version`
- Set `HDRA.Minimum Version` appropriately
- Document migration path

---

## Appendix A: Example File (Hex Dump)

```
4B 57 45 56                    # Magic: "KWEV"

4C 49 4E 4B                    # Chunk: "LINK"
00 00 00 00 00 00 00 0F        # Size: 15 bytes
00                             # Type: REL (0)
00 0B                          # Path len: 11
73 74 61 74 69 63 2E 6B        # Path: "static.kwev"
77 65 76
XX XX XX XX                    # CRC32C

45 56 4E 54                    # Chunk: "EVNT"
00 00 00 00 00 00 00 38        # Size: 56 bytes
00 02                          # Event count: 2
...                            # Event data
4E 4F 4E 45                    # CRC: "NONE" (unfinalized)

45 4F 46 21                    # Chunk: "EOF!"
00 00 00 00 00 00 03 00        # Size: 768 (file size)
AA AA AA AA                    # CRC: 0xAAAAAAAA (sentinel)
```

---

## Appendix B: References

- [CRC-32C (Castagnoli)](https://en.wikipedia.org/wiki/CRC-32#Castagnoli)
- [Big Endian Encoding](https://en.wikipedia.org/wiki/Endianness)
- [Zstandard Dictionary Compression](https://facebook.github.io/zstd/#small-data)
- [QuestDB Documentation](https://questdb.io/docs/)
