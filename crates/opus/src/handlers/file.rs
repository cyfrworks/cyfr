// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::answer::{TO_A_TURN, page, room};
use prima::piece::{Piece, piece};
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal, b64};
use sanctum::{Admitted, Repeat};

use crate::Opus;
use crate::core::files::OfferState;
use crate::files::asks::Came;
use crate::files::offers::{Made, Offer, Offering};
use crate::files::receipts::Landed;
use crate::files::tree::{Entry, Held, Stands, Wrote};
use crate::ops::file::{self, Content};
use crate::ops::{
    FileAccept, FileAcceptAnswer, FileDecline, FileDeclineAnswer, FileDelete, FileDeleteAnswer,
    FileHandlers, FileList, FileListAnswer, FileLook, FileLookAnswer, FileMove, FileMoveAnswer,
    FileOffer, FileOfferAnswer, FileOffers, FileOffersAnswer, FileRead, FileReadAnswer,
    FileWithdraw, FileWithdrawAnswer, FileWrite, FileWriteAnswer,
};

/// The most of a folder, and the most offers, one answer lists.
const FILES: usize = 200;
const OFFERS: usize = 16;

const NOT_BASE64: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("content_invalid"),
    "The file's content isn't valid base64.",
);

/// The piece of `bytes` that begins at `from`, as an answer has it, and where
/// the next one does.
fn content(bytes: &[u8], from: Option<u64>) -> Result<(file::Piece, Option<u64>), Refusal> {
    let (held, next) = piece(bytes, from, TO_A_TURN)?;
    let held = match held {
        Piece::Text(text) => file::Piece::Text(text.to_owned()),
        Piece::Bytes(bytes) => file::Piece::Base64(b64::encode(bytes)),
    };
    Ok((held, next))
}

impl From<Entry> for file::Listed {
    fn from(entry: Entry) -> Self {
        match entry {
            Entry::Folder(name) => Self::Folder(name.trim_end_matches('/').to_owned()),
            Entry::File {
                name,
                size,
                revision,
                written_at,
            } => Self::File(file::File {
                name,
                size,
                revision,
                written_at,
            }),
        }
    }
}

impl From<OfferState> for file::OfferState {
    fn from(state: OfferState) -> Self {
        match state {
            OfferState::Offered => Self::Offered,
            OfferState::Accepted => Self::Accepted,
            OfferState::Declined => Self::Declined,
            OfferState::Withdrawn => Self::Withdrawn,
            OfferState::Ended => Self::Ended,
        }
    }
}

impl From<Offer> for file::Offer {
    fn from(offer: Offer) -> Self {
        let files = offer.files.into_iter().map(|file| file::Offered {
            name: file.name,
            size: file.size,
        });
        Self {
            offer: offer.id,
            from: offer.sender,
            to: offer.recipient,
            files: files.collect(),
            state: offer.state.into(),
            offered_at: offer.offered_at,
            expires_at: offer.expires_at,
        }
    }
}

impl From<Landed> for file::Landed {
    fn from(Landed { name, path }: Landed) -> Self {
        Self { name, path }
    }
}

impl From<Made> for FileOfferAnswer {
    fn from(Made { id, expires_at }: Made) -> Self {
        Self::Offered {
            offer: id,
            expires_at,
        }
    }
}

impl From<Offering> for FileOfferAnswer {
    fn from(offering: Offering) -> Self {
        match offering {
            Offering::Made(made) => made.into(),
            Offering::Asked(card) => Self::Asked { card },
        }
    }
}

impl From<Wrote> for FileWriteAnswer {
    fn from(wrote: Wrote) -> Self {
        match wrote {
            Wrote::Written(Stands { revision, size, .. }) => Self::Written {
                revision,
                size,
                already: None,
            },
            Wrote::Had(Stands { revision, size, .. }) => Self::Written {
                revision,
                size,
                already: Some(true),
            },
            Wrote::Changed(Stands { revision, size, .. }) => Self::Changed { revision, size },
        }
    }
}

impl FileHandlers for Opus {
    fn accept(
        &self,
        call: Admitted<FileAccept>,
    ) -> BoxFuture<'_, Result<FileAcceptAnswer, Refusal>> {
        Box::pin(async move {
            let offer = call.args().offer;
            let files = self.files().accept(call).await?;
            let files = files.into_iter().map(Into::into).collect();
            Ok(FileAcceptAnswer::Accepted { offer, files })
        })
    }

    fn decline(
        &self,
        call: Admitted<FileDecline>,
    ) -> BoxFuture<'_, Result<FileDeclineAnswer, Refusal>> {
        Box::pin(async move {
            let offer = call.args().offer;
            self.files().decline(call).await?;
            Ok(FileDeclineAnswer::Declined(file::Ended { offer }))
        })
    }

    fn delete(
        &self,
        call: Admitted<FileDelete>,
    ) -> BoxFuture<'_, Result<FileDeleteAnswer, Refusal>> {
        Box::pin(async move {
            Ok(match self.files().delete(call).await? {
                Came::Done(files) => FileDeleteAnswer::Deleted { files },
                Came::Asked(card) => FileDeleteAnswer::Asked { card },
            })
        })
    }

    fn list(&self, call: Admitted<FileList>) -> BoxFuture<'_, Result<FileListAnswer, Refusal>> {
        Box::pin(async move {
            let room = room(call.execution().is_some());
            let (found, whole) = self.files().list(call, FILES + 1).await?;
            let names: Vec<_> = found.iter().map(|it| it.name().to_owned()).collect();
            let files: Vec<file::Listed> = found.into_iter().map(Into::into).collect();
            let (files, more) = page(files, FILES, room);
            Ok(FileListAnswer::Files {
                next: names
                    .into_iter()
                    .take(files.len())
                    .next_back()
                    .filter(|_| more),
                files,
                whole: whole.map(|whole| file::Whole {
                    files: whole.files,
                    size: whole.size,
                    digest: whole.digest.to_string(),
                }),
            })
        })
    }

    fn r#move(&self, call: Admitted<FileMove>) -> BoxFuture<'_, Result<FileMoveAnswer, Refusal>> {
        Box::pin(async move {
            let to = call.args().to.clone();
            Ok(match self.files().r#move(call).await? {
                Came::Done(files) => FileMoveAnswer::Moved { to, files },
                Came::Asked(card) => FileMoveAnswer::Asked { card },
            })
        })
    }

    fn offer(&self, call: Admitted<FileOffer>) -> BoxFuture<'_, Result<FileOfferAnswer, Refusal>> {
        Box::pin(async move { Ok(self.files().offer(call).await?.into()) })
    }

    fn offer_repeat(
        &self,
        call: Repeat<FileOffer>,
    ) -> BoxFuture<'_, Result<FileOfferAnswer, Refusal>> {
        Box::pin(async move { Ok(self.files().offered(call).await?.into()) })
    }

    fn offers(
        &self,
        call: Admitted<FileOffers>,
    ) -> BoxFuture<'_, Result<FileOffersAnswer, Refusal>> {
        Box::pin(async move {
            let room = room(call.execution().is_some());
            let found = self.files().offers(call, OFFERS + 1).await?;
            let offers: Vec<file::Offer> = found.into_iter().map(Into::into).collect();
            let (offers, more) = page(offers, OFFERS, room);
            Ok(FileOffersAnswer::Offers {
                next: offers.last().filter(|_| more).map(|last| last.offer),
                offers,
            })
        })
    }

    fn read(&self, call: Admitted<FileRead>) -> BoxFuture<'_, Result<FileReadAnswer, Refusal>> {
        Box::pin(async move {
            let from = call.args().from;
            let (Held { revision, size, .. }, bytes) = self.files().read(call).await?;
            let (content, next) = content(&bytes, from)?;
            Ok(FileReadAnswer::Piece {
                revision,
                size,
                content,
                next,
            })
        })
    }

    fn look(&self, call: Admitted<FileLook>) -> BoxFuture<'_, Result<FileLookAnswer, Refusal>> {
        Box::pin(async move {
            let (held, picture) = self.files().look(call).await?;
            Ok(FileLookAnswer::Picture {
                revision: held.revision,
                blob: held.blob.digest.to_string(),
                media_type: picture.kind.media_type().to_owned(),
                size: held.size,
                width: picture.width.into(),
                height: picture.height.into(),
            })
        })
    }

    fn withdraw(
        &self,
        call: Admitted<FileWithdraw>,
    ) -> BoxFuture<'_, Result<FileWithdrawAnswer, Refusal>> {
        Box::pin(async move {
            let offer = call.args().offer;
            self.files().withdraw(call).await?;
            Ok(FileWithdrawAnswer::Withdrawn(file::Ended { offer }))
        })
    }

    fn write(&self, call: Admitted<FileWrite>) -> BoxFuture<'_, Result<FileWriteAnswer, Refusal>> {
        Box::pin(async move {
            let given = match &call.args().content {
                Content::Text(text) => text.clone().into_bytes(),
                Content::Base64(text) => b64::decode(text).ok_or(NOT_BASE64)?,
            };
            Ok(match self.files().write(call, given).await? {
                Came::Done(wrote) => wrote.into(),
                Came::Asked(card) => FileWriteAnswer::Asked { card },
            })
        })
    }
}
