cuda_tile.module @m {
  entry @fp8_blk_gemm_tail_f32(%arg0: tile<ptr<f8E4M3FN>>, %arg1: tile<ptr<f8E4M3FN>>, %arg2: tile<ptr<f32>>, %arg3: tile<ptr<f32>>, %arg4: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <f32: 0.0> : tile<128x64xf32>
    %2 = constant <i32: 0> : tile<i32>
    %3 = constant <i32: 3> : tile<i32>
    %4 = constant <i32: 1> : tile<i32>
    %5 = for %6 in (%2 to %3, step %4) : tile<i32> iter_values(%7 = %1) -> (tile<128x64xf32>) {
      %8 = assume div_by<16>, %arg0 : tile<ptr<f8E4M3FN>>
      %9 = make_tensor_view %8, shape = [131, 259], strides = [259, 1] : tensor_view<131x259xf8E4M3FN, strides=[259, 1]>
      %10 = make_partition_view %9 : partition_view<tile=(128x128), padding_value = zero, tensor_view<131x259xf8E4M3FN, strides=[259, 1]>, dim_map=[0, 1]>
      %11, %12, %13 = get_tile_block_id : tile<i32>
      %14, %15 = load_view_tko weak %10[%11, %6] token=%0 : partition_view<tile=(128x128), padding_value = zero, tensor_view<131x259xf8E4M3FN, strides=[259, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<128x128xf8E4M3FN>, token
      %16 = assume div_by<16>, %arg1 : tile<ptr<f8E4M3FN>>
      %17 = make_tensor_view %16, shape = [259, 195], strides = [195, 1] : tensor_view<259x195xf8E4M3FN, strides=[195, 1]>
      %18 = make_partition_view %17 : partition_view<tile=(128x64), padding_value = zero, tensor_view<259x195xf8E4M3FN, strides=[195, 1]>, dim_map=[0, 1]>
      %19, %20, %21 = get_tile_block_id : tile<i32>
      %22, %23 = load_view_tko weak %18[%6, %20] token=%0 : partition_view<tile=(128x64), padding_value = zero, tensor_view<259x195xf8E4M3FN, strides=[195, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<128x64xf8E4M3FN>, token
      %24 = assume div_by<16>, %arg2 : tile<ptr<f32>>
      %25 = make_tensor_view %24, shape = [131, 3], strides = [3, 1] : tensor_view<131x3xf32, strides=[3, 1]>
      %26 = make_partition_view %25 : partition_view<tile=(128x1), padding_value = zero, tensor_view<131x3xf32, strides=[3, 1]>, dim_map=[0, 1]>
      %27, %28 = load_view_tko weak %26[%11, %6] token=%0 : partition_view<tile=(128x1), padding_value = zero, tensor_view<131x3xf32, strides=[3, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<128x1xf32>, token
      %29, %30, %31 = get_tile_block_id : tile<i32>
      %32 = constant <i32: 2> : tile<i32>
      %33 = divi %30, %32 signed : tile<i32>
      %34 = assume div_by<16>, %arg3 : tile<ptr<f32>>
      %35 = make_tensor_view %34, shape = [3, 2], strides = [2, 1] : tensor_view<3x2xf32, strides=[2, 1]>
      %36 = make_partition_view %35 : partition_view<tile=(1x1), padding_value = zero, tensor_view<3x2xf32, strides=[2, 1]>, dim_map=[0, 1]>
      %37, %38 = load_view_tko weak %36[%6, %33] token=%0 : partition_view<tile=(1x1), padding_value = zero, tensor_view<3x2xf32, strides=[2, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1xf32>, token
      %39 = broadcast %37 : tile<1x1xf32> -> tile<128x1xf32>
      %40 = mulf %27, %39 rounding<nearest_even> : tile<128x1xf32>
      %41 = mmaf %14, %22, %1 : tile<128x128xf8E4M3FN>, tile<128x64xf8E4M3FN>, tile<128x64xf32>
      %42 = broadcast %40 : tile<128x1xf32> -> tile<128x64xf32>
      %43 = fma %41, %42, %7 rounding<nearest_even> : tile<128x64xf32>
      continue %43 : tile<128x64xf32>
    }
    %44 = assume div_by<16>, %arg4 : tile<ptr<f32>>
    %45 = make_tensor_view %44, shape = [131, 195], strides = [195, 1] : tensor_view<131x195xf32, strides=[195, 1]>
    %46 = make_partition_view %45 : partition_view<tile=(128x64), padding_value = zero, tensor_view<131x195xf32, strides=[195, 1]>, dim_map=[0, 1]>
    %47, %48, %49 = get_tile_block_id : tile<i32>
    %50, %51, %52 = get_tile_block_id : tile<i32>
    %53 = store_view_tko weak %5, %46[%47, %51] token=%0 : tile<128x64xf32>, partition_view<tile=(128x64), padding_value = zero, tensor_view<131x195xf32, strides=[195, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
