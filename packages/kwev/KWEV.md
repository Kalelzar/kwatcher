# KWatcher Event File Format Specification (KWEV)

**Version:** 1.1  
**Status:** Draft  
**Last Updated:** 2026-12-20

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
│ Event Chunks (repeated) │  EVN2, EMT2, EDA2, ECPT, EVNC (old files: EVNT, EMTA, EDAT)
├─────────────────────────┤
│ Terminal Chunk          │  EOF! or SEV2 (old files: SEVT) (mutually exclusive)
└─────────────────────────┘
```

**Terminal Chunks:**

A file MUST end with exactly one terminal chunk type:

- **EOF!**: Standard end-of-file marker with file size validation
- **SEV2**: Streamed event chunk for rolling recorders (self-terminating); old files carry its narrow form, SEVT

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

Readers MUST validate the CRC32 for each chunk unless it is `"NONE"`. Invalid checksums indicate corruption and SHOULD halt processing of THAT chunk. If the corrupt chunk is an event chunk (EVN2 or EVNT), a reader MAY proceed with processing the file.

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
| 2       | They also say when the event was handled, how long it took and how it ended (§4.7.1). Readers of version 1 can read it, so `Minimum Version` stays 1 |

**Version history:** the wide event chunks (EVN2, EMT2, EDA2, SEV2; §4.16) did not change `Version`: each wide chunk carries its own format version instead (§4.16.1). A version 1 file may hold the old event chunks (EVNT, EMTA, EDAT, SEVT), the wide ones, or both.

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

### 4.7 EVNT - Events (Data; old form)

Contains one or more serialized events with both data and properties. Multiple EVNT chunks MAY appear in a file.

EVNT is the old, narrow form of EVN2 (§4.16.2): writers write EVN2 only; readers MUST still read EVNT, which old files carry. The encoding rules for Data and Properties below apply to both.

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

#### 4.7.1 Properties

Properties are a ZON struct. Readers MUST ignore fields they don't know, and accept any order.

| Field             | Meaning                                                                                        | Left out when                      |
|-------------------|------------------------------------------------------------------------------------------------|------------------------------------|
| `.attempts`       | Delivery attempts                                                                              | 0                                  |
| `.correlation_id` | The correlation id (§5.7), as a string                                                         | unset                              |
| `.at`             | When a consumer picked the event up: µs after the correlation id's timestamp, or since 1970 without a correlation id. Negative when the clock of the machine that began the trace is ahead | never (version 2)                  |
| `.dur`            | From pick-up until the handler was done, µs                                                    | never (version 2)                  |
| `.wait`           | From enqueueing until pick-up, µs                                                              | under 1 ms, or it never queued     |
| `.err`            | The name of the error the handler ended with, `"Canceled"` when it called itself off           | it succeeded                       |
| `.http_status`    | The status an HTTP driver served or received                                                   | other drivers, or no response      |
| `.redacted`       | `true`: Data has fingerprints in place of secrets                                              | it has none                        |

`.dur` and `.wait` come from a monotonic clock, `.at` from the wall clock. A missing `.err` only means success in files of version 2.

Properties stay readable where payloads are encrypted (§4.10), so nothing variable or confidential may go into them: names of errors and numbers, but no paths, routing keys or messages.

The reference encoding is:

- **Data**: the event payload as compact ZON (no whitespace, defaulted optional fields omitted). A driver MAY define its own binary encoding for its event payloads.
- **Properties**: a compact ZON struct with the canonical forms:

```
.{.correlation_id="<64 hex>"}
.{.attempts=N,.correlation_id="<64 hex>"}
```

  `attempts` MUST be omitted when 0.

**Limits:**

All counts and lengths in EVNT are u16: the event count and the per-event data and properties lengths. That limit (65535-byte data and properties) is why EVN2 replaced it. The definition chunks keep their u16 counts and lengths (driver and mapping counts, string lengths, the client name length). Writers MUST split events across multiple chunks rather than overflow a count, and a writer given a value that does not fit its field MUST fail with an error rather than truncate it.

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

### 4.8 EMTA - Event Metadata (Optional; old form)

Contains event metadata (properties) only, without data payloads. Used for production deployments where payloads contain PII and should not be stored.

EMTA is the old, narrow form of EMT2 (§4.16.3); writers write EMT2 only, readers read both.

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

### 4.9 EDAT - Event Data (Optional; old form)

Contains event data payloads only, paired with a preceding EMTA chunk. The nth payload corresponds to the nth event in the paired EMTA.

EDAT is the old, narrow form of EDA2 (§4.16.4); writers write EDA2 only, readers read both.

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

Contains encrypted event data, paired with a preceding EMT2 (or, in old files, EMTA) chunk. The entire payload blob is encrypted.

**On-disk format:**

| Field              | Type      | Description                      |
|--------------------|-----------|----------------------------------|
| Key ID             | 16 bytes  | Id of the encryption key; a CRPT chunk (§4.11) MUST declare it |
| Nonce              | 12 bytes  | Unique nonce for this chunk      |
| Encrypted Data Len | u64       | Length of ciphertext             |
| Encrypted Data     | len bytes | The encrypted payload chunk (below) |
| Auth Tag           | 16 bytes  | AEAD authentication tag          |

The Encrypted Data Len MUST account for the whole payload (chunk size = 52 + len); anything else is corruption.

**Behavior:**

The plaintext is one whole chunk (name, size, payload, CRC): an EVNC (zstd, no dictionary) that holds exactly one EDA2, since ciphertext does not compress. Readers MUST also take a plain EDA2 there. Its payload count MUST equal the EMT2's event count.

The additional authenticated data is

```
"kwev.ecpt.v1" || 0x00 || key id (16 bytes) || BLAKE3-256(the EMT2 chunk: name, size, payload, CRC)
```

so an ECPT opens only behind the exact EMT2 it was made for. Tools without the key MUST therefore copy an EMT2 and its ECPT unchanged and together; they may put the pair into another EVNC, but may not merge or split pairs. Writers MUST use a fresh random nonce for every ECPT.

Pairing with the EMT2 before it is §4.16.6. Readers that do not decrypt carry the envelope as it is.

`kwev encrypt` seals the payloads of existing files in place, `kwev decrypt` writes a readable copy, and `kwev keygen` prints a new key as `<key id, 32 hex digits>:<key, base64>`.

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

Names a key that ECPT chunks of this file use, and its algorithm; one chunk per key. The key itself is never in a file.

**On-disk format:**

| Field     | Type     | Description              |
|-----------|----------|--------------------------|
| Key ID    | 16 bytes | Random id of this key    |
| Algorithm | u8       | Encryption algorithm     |

**Algorithm values:**

| Value | Algorithm           |
|-------|---------------------|
| 0     | AES-256-GCM         |
| 1     | ChaCha20-Poly1305   |

Writers use ChaCha20-Poly1305. AES-256-GCM is reserved: nothing implements it, and a reader asked to decrypt it reports an error.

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

The compressed data, when decompressed, contains one or more valid EVN2, EMT2, EDA2 or ECPT chunks (EVNT, EMTA, or EDAT in old files): EVNC wraps whichever event chunks it is given. An EMT2 inside pairs only with the chunk after it inside the same EVNC (§4.16.6). Unknown sized chunks inside are skipped as anywhere else (§11.2); a wide chunk of an unknown format version inside is refused (§4.16.1).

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

### 4.15 SEVT - Streamed Event (Terminal; old form)

The streamed event chunk is a special case chunk used by rolling recorders. It is a terminal chunk like EOF!, so they are mutually exclusive. There can be no chunks except more streamed event chunks (SEVT or SEV2) after a SEVT chunk.

SEVT is the old, narrow form of SEV2 (§4.16.5): writers write SEV2 only; readers MUST still read SEVT. Everything in this section applies to SEV2 too, except where §4.16.5 says otherwise.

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

#### 4.15.6 Following a Live Chunk (Informative)

A reader may follow a file while its writer is still appending to it (`kwev.Tail` in the reference implementation). It then sees the writer mid-write: a record half written, an end marker partly overwritten. It moves past bytes only once they can no longer change:

- a record once its CRC verifies and the file has room for an end marker after it. The reference writer takes a record back (rewriting the previous end marker over it) only when the marker after it does not fit, so a record whose marker slot lies inside the file is final;
- a chunk header once a record or end marker after it verifies with its salt, so a half-written salt is never trusted;
- an end marker only once another SEVT/SEV2 chunk follows it.

Anything else is not complete yet, and the reader looks again later; how often is up to it. Once it knows the writer has stopped, it reads what is left with the recovery procedure (§4.15.3), from the file as it now is: bytes read while the writer ran may hold a record the writer has since taken back.

---

### 4.16 Wide Event Chunks: EVN2, EMT2, EDA2, SEV2

The old event chunks limit data and properties to 65535 bytes each (u16 lengths). Each chunk that holds events has a **wide** version with u32 counts and lengths and its own format version:

| Chunk  | Replaces | Contents |
|--------|----------|----------|
| `EVN2` | `EVNT`   | u16 format version = 1, u32 event count, then events: u16 event id, u32 data length, u32 properties length, data, properties |
| `EMT2` | `EMTA`   | u16 format version = 1, u32 count, then u16 event id, u32 properties length, properties |
| `EDA2` | `EDAT`   | u16 format version = 1, u32 count, then u32 data length, data; pairs with `EMT2` |
| `SEV2` | `SEVT`   | name, u16 format version = 1, 32-byte salt, then SEVT's record chain and end marker; a record body is an `EVN2` event, so its size is `10 + data_len + properties_len` |

- Writers write only the wide chunks. Readers read both forms: old files stay readable, and `kwev consolidate` repacks old chunks into wide ones (its output holds EVN2 chunks, inside EVNC when compressed; EMT2/EMTA + EDA2/EDAT pairs become EVN2, and events recorded without payloads stay EMT2). `kwev consolidate` carries an EMT2 and its ECPT over unchanged, with the CRPT chunks of all inputs; it refuses an ECPT whose key no CRPT declares.
- EVNC (§4.13) holds EVN2, EMT2, EDA2 and ECPT chunks (old files: EVNT, EMTA, EDAT), and ECPT (§4.10) wraps an EDA2 (EDAT in old files): wrappers hold whichever event chunks they are given.
- The meaning of Data and Properties is EVNT's (§4.7).
- A writer given a count or length that does not fit its u32 field (or a SEV2 record whose size does not fit its u32 size field) MUST fail with an error; it MUST NOT truncate the value.

#### 4.16.1 Format Version

Every wide chunk opens with a u16 format version: first in the payload of EVN2, EMT2 and EDA2, right after the name in SEV2. This specification defines version 1. A reader MUST refuse a wide chunk whose format version it does not know (an error, not a torn or skipped chunk). A later layout change to one wide chunk bumps that chunk's version only.

#### 4.16.2 EVN2 - Events

**On-disk format:**

| Field          | Type    | Description                  |
|----------------|---------|------------------------------|
| Format Version | u16     | 1                            |
| Event Count    | u32     | Number of events             |
| Events         | Event[] | Array of events              |

**Event entry:**

| Field          | Type      | Description                  |
|----------------|-----------|------------------------------|
| Event ID       | u16       | Global event type identifier |
| Data Len       | u32       | Length of event data         |
| Properties Len | u32       | Length of properties         |
| Data           | data_len  | Event-specific payload       |
| Properties     | prop_len  | Framework metadata           |

#### 4.16.3 EMT2 - Event Metadata

| Field          | Type            | Description              |
|----------------|-----------------|--------------------------|
| Format Version | u16             | 1                        |
| Event Count    | u32             | Number of events         |
| Events         | MetadataEvent[] | Event ID (u16), Properties Len (u32), Properties |

#### 4.16.4 EDA2 - Event Data

Paired with the preceding EMT2 chunk: the nth payload belongs to the nth event.

| Field          | Type      | Description                       |
|----------------|-----------|-----------------------------------|
| Format Version | u16       | 1                                 |
| Payload Count  | u32       | Number of payloads                |
| Payloads       | Payload[] | Data Len (u32), Data              |

#### 4.16.5 SEV2 - Streamed Event (Terminal)

SEV2 is SEVT (§4.15) with these differences:

```
┌──────────────┬────────────────┬─────────────┬───────────────────────────────┬────────────────┐
│ Name "SEV2"  │ Format Version │ Random Salt │ Contents                      │ End Marker     │
│ (4 bytes)    │ (u16 = 1)      │ (32 bytes)  │ (Until end marker is reached) │ (44 bytes)     │
└──────────────┴────────────────┴─────────────┴───────────────────────────────┴────────────────┘
```

- The end marker's name field is `"SEV2"`; a marker naming SEVT does not seal a SEV2 chunk (and the reverse).
- A record body is one EVN2 event (`u16 event_id ; u32 data_len ; u32 properties_len ; data ; properties`), so a record's size is `10 + data_len + properties_len`. The record CRC is computed as in SEVT: over salt || size || body.
- Recovery (§4.15.3), skipping (§4.15.4) and writer discipline (§4.15.5) are SEVT's. A reader cannot bound a SEV2 record size below the u32 maximum; a size that exceeds the bytes remaining tears the chunk as in SEVT.
- A SEV2 chunk whose format version the reader does not know is an error (§4.16.1), not a torn chunk.
- A file may hold SEVT and SEV2 chunks one after another (e.g. an old recording followed by a new one); either may follow the other.

#### 4.16.6 Pairing EMT2 with EDA2 or ECPT

An EMT2 chunk (EMTA in old files) holds events without their payloads. The chunk right after it decides where the payloads are:

- **EDA2 (or EDAT):** the nth payload is the nth event's data. The payload count MUST equal the EMT2's event count; a mismatch is corruption.
- **ECPT:** the payloads are encrypted (§4.10). A reader that does not decrypt them reads the events with no data.
- **Anything else** (another event chunk, a definition chunk, EOF!, the end of an EVNC's contents): the events were recorded without payloads.

An EDA2 (EDAT) or ECPT chunk that does not come right after an EMT2 (EMTA) chunk is corruption. A pair never crosses an EVNC boundary: an EMT2 at the end of an EVNC's contents has no payloads, and an EDA2 at the start of one pairs with nothing. An unknown chunk skipped by its size (§11.2) between an EMT2 and its EDA2 or ECPT does not break the pair.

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

1. Calculate real CRC over entire EVN2 chunk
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

### 7.4 EOF! vs SEV2

Both are terminal chunks but serve different use cases:

| Aspect | EOF! | SEV2 |
|--------|------|------|
| Use case | Batch/buffered writes | Rolling/streaming writes |
| Chunk framing | Standard (size in header) | Custom (record chain) |
| Crash granularity | Entire EVN2 chunk | Per-record |
| CRC calculation | Deferred ("NONE" marker) | Per-record |
| Skip without reading | Yes (use size field) | No (must walk records) |
| File size validation | Yes (stored in chunk) | No |
| Recovery complexity | Simple | Walk record chain |

**When to use EOF!:**

- Buffered writes with periodic flush
- Files that are finalized before close
- When skip-without-read is important

**When to use SEV2:**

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
   ├─ Parse KWEV → extract EMT2 events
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
| EMT2 (properties only) | 100 bytes/event | ~3 bytes/event | 33:1 |
| EDA2 (payloads) | 200 bytes/event | ~10 bytes/event | 20:1 |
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
EVN2 (events, CRC="NONE")
EOF! (file_size, 0xAAAAAAAA)
```

### 10.2 Self-Contained File

```
KWEV magic
HDRA (client info)
DRVS (driver definitions)
ETYP (event type mappings)
EVN2 (events)
EOF! (file_size, 0xAAAAAAAA)
```

### 10.3 Production Mode (No Payloads)

```
KWEV magic
HDRA
LINK → definitions.kwev
EMT2 (metadata only, no payloads)
EMT2 (more metadata)
EOF!
```

### 10.4 Encrypted Payloads

```
KWEV magic
HDRA
DRVS, ETYP, ROPH
CRPT (key id and algorithm)
EVNC (EMT2 with 1000 events, readable + ECPT with their 1000 payloads, encrypted)
EOF!
```

### 10.5 Compressed Archive

```
KWEV magic
HDRA
LINK → definitions.kwev (includes DICT)
EVNC (compressed EMT2 + EDA2 from January)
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
EVN2/EMT2/ECPT (events)
EOF!
```

### 10.7 Rolling Recorder (SEV2)

For continuous streaming with per-record crash safety:

```
KWEV magic
LINK → static.kwev (HDRA, DRVS, ETYP, ROPH)
SEV2:
  ├─ Format version (u16 = 1)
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

New sized chunk types are backward compatible by design: a reader MUST skip a chunk whose name it does not know by its size field (name, u64 size, that many bytes, u32 CRC). It still checks the skipped chunk's CRC (a mismatch is corruption, as for any chunk), and a size running past the end of the file is corruption too. This holds inside EVNC as well.

A reader cannot tell an unknown *terminal* chunk (one without the size framing, like SEV2 or SEVT) from a sized one: it reads the bytes after the name as a size, and the chunk then fails its CRC check or runs past the end of the file, so reading the file fails with an error (CRC mismatch or end of stream); the reader never guesses at the chunk's extent and returns none of its contents. After a SEV2/SEVT chunk, where only another streamed chunk may follow, an unknown name instead ends the file as a non-chunk tail (§4.15). A new terminal chunk therefore needs readers that know it before writers emit it.

A layout change to one wide event chunk bumps that chunk's own format version (§4.16.1); readers refuse versions they do not know.

**History:** 1.1 added the wide event chunks EVN2, EMT2, EDA2 and SEV2 (§4.16), which writers now write instead of EVNT, EMTA, EDAT and SEVT, and made unknown sized chunks skippable. It also wrote down how an EMT2 pairs with the EDA2 or ECPT after it (§4.16.6). `HDRA.Version` stayed 1 (§4.1).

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

45 56 4E 32                    # Chunk: "EVN2"
00 00 00 00 00 00 00 38        # Size: 56 bytes
00 01                          # Format version: 1
00 00 00 02                    # Event count: 2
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
