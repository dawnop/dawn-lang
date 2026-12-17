cuda_tile.module @m {
  entry @rmsnorm_bf16(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<f32>>, %arg2: tile<f32>, %arg3: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %3 = make_tensor_view %2, shape = [65, 256], strides = [256, 1] : tensor_view<65x256xbf16, strides=[256, 1]>
    %4 = make_partition_view %3 : partition_view<tile=(1x256), padding_value = zero, tensor_view<65x256xbf16, strides=[256, 1]>, dim_map=[0, 1]>
    %5, %6, %7 = get_tile_block_id : tile<i32>
    %8, %9 = load_view_tko weak %4[%5, %1] token=%0 : partition_view<tile=(1x256), padding_value = zero, tensor_view<65x256xbf16, strides=[256, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x256xbf16>, token
    %10 = ftof %8 rounding<nearest_even> : tile<1x256xbf16> -> tile<1x256xf32>
    %11 = mulf %10, %10 rounding<nearest_even> : tile<1x256xf32>
    %12 = reshape %11 : tile<1x256xf32> -> tile<256xf32>
    %13 = reduce %12 dim=0 identities=[0.0 : f32] : tile<256xf32> -> tile<f32> (%14: tile<f32>, %15: tile<f32>) {
      %16 = addf %14, %15 rounding<nearest_even> : tile<f32>
      yield %16 : tile<f32>
    }
    %17 = constant <f32: 256.0> : tile<f32>
    %18 = divf %13, %17 rounding<nearest_even> : tile<f32>
    %19 = addf %18, %arg2 rounding<nearest_even> : tile<f32>
    %20 = sqrt %19 rounding<nearest_even> : tile<f32>
    %21 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %22 = make_tensor_view %21, shape = [1, 256], strides = [256, 1] : tensor_view<1x256xf32, strides=[256, 1]>
    %23 = make_partition_view %22 : partition_view<tile=(1x256), padding_value = zero, tensor_view<1x256xf32, strides=[256, 1]>, dim_map=[0, 1]>
    %24, %25 = load_view_tko weak %23[%1, %1] token=%0 : partition_view<tile=(1x256), padding_value = zero, tensor_view<1x256xf32, strides=[256, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x256xf32>, token
    %26 = reshape %20 : tile<f32> -> tile<1x1xf32>
    %27 = broadcast %26 : tile<1x1xf32> -> tile<1x256xf32>
    %28 = divf %10, %27 rounding<nearest_even> : tile<1x256xf32>
    %29 = mulf %28, %24 rounding<nearest_even> : tile<1x256xf32>
    %30 = assume div_by<16>, %arg3 : tile<ptr<f32>>
    %31 = make_tensor_view %30, shape = [65, 256], strides = [256, 1] : tensor_view<65x256xf32, strides=[256, 1]>
    %32 = make_partition_view %31 : partition_view<tile=(1x256), padding_value = zero, tensor_view<65x256xf32, strides=[256, 1]>, dim_map=[0, 1]>
    %33, %34, %35 = get_tile_block_id : tile<i32>
    %36 = store_view_tko weak %29, %32[%5, %34] token=%0 : tile<1x256xf32>, partition_view<tile=(1x256), padding_value = zero, tensor_view<65x256xf32, strides=[256, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
