function unavailable() {
  throw new Error('This operation is available through the Render service.');
}

export {unavailable as load};
export default unavailable;
